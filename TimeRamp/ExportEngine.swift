import CoreImage
import Accelerate
import AVFoundation
import CoreVideo
import Foundation
import os
import Vision

struct ExportOptions: Equatable {
    enum Mode: String, CaseIterable { case rife = "RIFE v4", anime = "RIFE anime", flow = "Optical flow", blend = "Frame blend" }
    enum Quality: String, CaseIterable { case max = "Max", balanced = "Balanced", fast = "Fast" }
    var mode: Mode = .rife
    var quality: Quality = .balanced     // v4: network runs at full / 1/2 / 1/4 size, final warp always full size
    var precut = false                   // strip dead (duplicate / non-moving) frames before interpolating, like an anime precut
    var holdSwaps = false                // hold a frame across very fast drawing swaps (off by default: it makes busy action step)
    var autoModel = false                // Flowframes: pick RIFE anime for clips drawn on 2s/3s, RIFE v4 otherwise
    var useGPU = false                   // only honored in the GPU build
    var outputFPS: Double = 0            // 0 = match source, > 0 = fixed fps, < 0 = multiple of the source fps (-2 = 2x)
    var sceneCuts = true
    var cutSensitivity = 0.15            // mean luma delta that counts as a hard cut
    var dedupe = true                   // anime on 2s/3s: stretch interpolation across unique frames
    var panLock = true                   // camera pans are shifted as one rigid layer (no RIFE wobble on lines)
    var autoDedupe = true                // switch de-duplication on by itself when the clip is drawn on 2s/3s
    var dupThreshold = 0.004
    var aiOnlyWhenSlow = false            // frames that already land on a new source frame use that frame, no synthesis
    var includeAudio = true              // audio follows the retiming: reversed, frozen (silent) and speed-changed like the video
    var motionBlur = false               // optical-flow blur: every pixel is smeared along its own motion
    var shutterAngle = 180.0             // blur length, degrees 45...360 (360 = a full frame interval)
    enum BlurDirection: String, CaseIterable { case backward = "Backward", centered = "Centered", forward = "Forward" }
    var blurDirection: BlurDirection = .backward
    var blurHD = false                   // slower, more accurate optical flow
    var flowSmooth = 0.5                 // 0...1 vector smoothing: flow that only differs by noise is pulled onto the camera move
    var flowEdge = 0.5                   // 0...1 edge preservation: mismatched pixels fall back to the nearer frame sooner (sharper lines)
    // Live preview: render a short, downscaled window of the SAME export (same time map, same synthesis) instead of the whole clip.
    var previewCenter: Double? = nil     // source position 0...1 to render around, nil = the whole clip
    var previewSeconds = 2.0
    var previewMaxSide = 0               // longest side in pixels, 0 = full size
    var holds: [ClosedRange<Double>] = []  // clip fractions locked to real frames, no AI
    var holdRedraws = true                   // no AI between two different drawings (it ghosts)
    var cutStill = true                      // remove near-still moments after export
    var redoBad = true                       // second attempt for frames Warp guard rejects
    var auditCuts = false                    // save output frames around cuts as PNGs
    var warpGuard = true                 // replace AI blocks that have no match in either source frame by the nearer source frame
    var maxHold = 0.12                   // longest time one picture may stay on screen before the rest is cut (seconds)
    var trimTail = true                  // cut a creeping end that no longer moves the picture (explicit freezes are kept)
    var speedScale = 1.0                 // 0.5 = the whole edit plays twice as long; the project's curve and graph are not changed
}

/// Remembers what the export is doing: shows it on screen when nothing moves, and keeps it if iOS kills the app.
/// Warp guard. Research on flow-based interpolators (RIFE and others) is consistent: they fail on large non-rigid motion and occlusions, and
/// the failure shows up as texture or colour that exists in neither source frame. For each 32 px block of an AI frame this checks whether its
/// line detail and brightness can be found in either source frame within the motion range (+-3 blocks). If not, the block is replaced by the
/// nearer source frame: a local hold instead of garbage.
private final class WarpGuard {
    private let bs = 32, reach = 3
    private var key = (-1, -1)
    private var gA: [Float] = [], gB: [Float] = [], mA: [Float] = [], mB: [Float] = []
    private var cols = 0, rows = 0

    private func stats(_ pb: CVPixelBuffer) -> (g: [Float], m: [Float], c: Int, r: Int) {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), st = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return ([], [], 0, 0) }
        let c = (w + bs - 1) / bs, r = (h + bs - 1) / bs
        var g = [Float](repeating: 0, count: c * r), m = g, n = g
        @inline(__always) func luma(_ x: Int, _ y: Int) -> Int { let p = base + y * st + x * 4; return (Int(p[0]) * 29 + Int(p[1]) * 150 + Int(p[2]) * 77) >> 8 }
        var y = 0
        while y < h - 2 {
            var x = 0
            while x < w - 2 {
                let l = luma(x, y), k = (y / bs) * c + x / bs
                g[k] += Float(abs(luma(x + 2, y) - l) + abs(luma(x, y + 2) - l)); m[k] += Float(l); n[k] += 1
                x += 2
            }
            y += 2
        }
        for k in 0..<c * r where n[k] > 0 { g[k] /= n[k]; m[k] /= n[k] }
        return (g, m, c, r)
    }

    /// Returns (replaced blocks, total blocks).
    func apply(synth: CVPixelBuffer, a: CVPixelBuffer, b: CVPixelBuffer, t: Double, key k: (Int, Int)) -> (Int, Int) {
        if k != key { let sa = stats(a), sb = stats(b); gA = sa.g; mA = sa.m; gB = sb.g; mB = sb.m; cols = sa.c; rows = sa.r; key = k }
        let ss = stats(synth)
        guard ss.c == cols, ss.r == rows, cols > 0 else { return (0, 0) }
        var bad: [Int] = []
        for j in 0..<rows { for i in 0..<cols {
            var gMax: Float = 0, lo: Float = 255, hi: Float = 0
            for dj in -reach...reach { for di in -reach...reach {
                let ii = i + di, jj = j + dj
                if ii < 0 || jj < 0 || ii >= cols || jj >= rows { continue }
                let q = jj * cols + ii
                gMax = max(gMax, gA[q], gB[q]); lo = min(lo, mA[q], mB[q]); hi = max(hi, mA[q], mB[q])
            } }
            let q = j * cols + i
            if ss.g[q] > 1.7 * gMax + 2 || ss.m[q] > hi + 24 || ss.m[q] < lo - 24 { bad.append(q) }
        } }
        if bad.isEmpty { return (0, cols * rows) }
        let src = t < 0.5 ? a : b
        CVPixelBufferLockBaseAddress(synth, []); CVPixelBufferLockBaseAddress(src, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(synth, []); CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        guard let dp = CVPixelBufferGetBaseAddress(synth), let sp = CVPixelBufferGetBaseAddress(src) else { return (0, cols * rows) }
        let w = CVPixelBufferGetWidth(synth), h = CVPixelBufferGetHeight(synth)
        let ds = CVPixelBufferGetBytesPerRow(synth), ssr = CVPixelBufferGetBytesPerRow(src)
        for q in bad {
            let x0 = (q % cols) * bs, y0 = (q / cols) * bs, x1 = min(x0 + bs, w), y1 = min(y0 + bs, h)
            for y in y0..<y1 { memcpy(dp + y * ds + x0 * 4, sp + y * ssr + x0 * 4, (x1 - x0) * 4) }
        }
        return (bad.count, cols * rows)
    }
}

/// Resident memory footprint of this app in MB (the number iOS uses for memory kills).
private func footprintMB() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : 0
}

private final class ExportWatch {
    static let key = "lastExportStage"
    static var last = ""
    private let lock = NSLock()
    private var stage = "start"
    private var since = Date()
    private var timer: DispatchSourceTimer?
    init(report: @escaping (String) -> Void) {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.lock.lock(); let s = self.stage; let idle = Date().timeIntervalSince(self.since); self.lock.unlock()
            if idle >= 15 { report("Stuck \(Int(idle))s at \(s) · \(os_proc_available_memory() / 1_048_576) MB free") }
        }
        t.resume(); timer = t
    }
    func mark(_ s: String) {
        lock.lock(); stage = s; since = Date(); Self.last = s; lock.unlock()
        UserDefaults.standard.set("\(s), \(os_proc_available_memory() / 1_048_576) MB free", forKey: Self.key)
    }
    func finish() { timer?.cancel(); UserDefaults.standard.removeObject(forKey: Self.key) }
}

private struct ExportError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private protocol FrameSource {
    func frames(_ wanted: [Int]) -> [Int: CVPixelBuffer]
}

private func makePool(_ w: Int, _ h: Int) -> CVPixelBufferPool? {
    let attrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
    var pool: CVPixelBufferPool?
    CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
    return pool
}

private func copyPixels(_ src: CVPixelBuffer, _ dst: CVPixelBuffer) {
    CVPixelBufferLockBaseAddress(src, .readOnly); CVPixelBufferLockBaseAddress(dst, [])
    defer { CVPixelBufferUnlockBaseAddress(src, .readOnly); CVPixelBufferUnlockBaseAddress(dst, []) }
    guard let s = CVPixelBufferGetBaseAddress(src), let d = CVPixelBufferGetBaseAddress(dst) else { return }
    let rows = CVPixelBufferGetHeight(dst), bytes = min(CVPixelBufferGetBytesPerRow(src), CVPixelBufferGetBytesPerRow(dst))
    let ss = CVPixelBufferGetBytesPerRow(src), ds = CVPixelBufferGetBytesPerRow(dst)
    for y in 0..<rows { memcpy(d + y * ds, s + y * ss, bytes) }
}

/// Small copies of frames for optical flow. Flow at 480 px costs a fraction of full-size flow and is plenty for a blur direction field;
/// the blur kernel reads the flow at any resolution and scales the vectors back up.
private final class Downscaler {
    private let pool: CVPixelBufferPool?
    let w: Int, h: Int
    init(srcW: Int, srcH: Int, maxSide: Int) {
        let k = min(1.0, Double(maxSide) / Double(max(srcW, srcH, 1)))
        let ww = max(16, Int((Double(srcW) * k).rounded()))
        let hh = max(16, Int((Double(srcH) * k).rounded()))
        w = ww; h = hh
        pool = makePool(ww, hh)
    }
    func scaled(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        guard let pool = pool else { return nil }
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let dst = made else { return nil }
        CVPixelBufferLockBaseAddress(src, .readOnly); CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly); CVPixelBufferUnlockBaseAddress(dst, []) }
        guard let sBase = CVPixelBufferGetBaseAddress(src), let dBase = CVPixelBufferGetBaseAddress(dst) else { return nil }
        var sb = vImage_Buffer(data: sBase, height: vImagePixelCount(CVPixelBufferGetHeight(src)),
                               width: vImagePixelCount(CVPixelBufferGetWidth(src)), rowBytes: CVPixelBufferGetBytesPerRow(src))
        var db = vImage_Buffer(data: dBase, height: vImagePixelCount(h),
                               width: vImagePixelCount(w), rowBytes: CVPixelBufferGetBytesPerRow(dst))
        let err = vImageScale_ARGB8888(&sb, &db, nil, vImage_Flags(kvImageNoFlags))
        return err == kvImageNoError ? dst : nil
    }
}

/// Decodes the source once, in order, keeping only the frames the current plan needs (forward-only edits).
private final class SequentialFrames: FrameSource {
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

/// Any-order access for reverse, freeze and motion blur. Frames come from short chunks kept as private copies (so the decoder's own
/// buffers are released at once). Moving forward continues one running reader, so every frame is decoded once; only a backward or far
/// jump restarts a reader (which costs a decode from the previous keyframe).
private final class RandomAccessFrames: FrameSource {
    private let asset: AVAsset, track: AVAssetTrack
    private let fps: Double, total: Int, chunk: Int, t0: Double
    private let pool: CVPixelBufferPool?
    private var chunks: [Int: [Int: CVPixelBuffer]] = [:]
    private var lru: [Int] = []
    private let lruCap: Int
    private var seen = Set<Int>()
    private(set) var decoded = 0, redecoded = 0
    let ringFrames: Int, cacheBytes: Int
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var nextChunk = -1
    private var pending: (idx: Int, buf: CVPixelBuffer)?

    init(asset: AVAsset, track: AVAssetTrack, fps: Double, total: Int, width: Int, height: Int, budget: Int) {
        self.asset = asset; self.track = track; self.fps = fps; self.total = total
        t0 = track.timeRange.start.seconds
        pool = makePool(width, height)
        // Frame cache sized from the memory budget: a ring of chunks, as many as fit (the whole clip when it fits).
        let fb = max(width * height * 4, 1), maxFrames = max(budget / fb, 9)
        let ch = min(32, max(3, maxFrames / 6))
        chunk = ch; lruCap = max(3, maxFrames / ch)
        ringFrames = ch * max(3, maxFrames / ch); cacheBytes = ringFrames * fb
    }

    func frames(_ wanted: [Int]) -> [Int: CVPixelBuffer] {
        var res: [Int: CVPixelBuffer] = [:]
        for w in wanted {
            let idx = min(max(w, 0), total - 1), c = idx / chunk
            if chunks[c] == nil { load(c) }
            if let f = chunks[c]?[idx] { res[w] = f }
            else if let near = chunks[c]?.min(by: { abs($0.key - idx) < abs($1.key - idx) })?.value { res[w] = near }
        }
        return res
    }

    private func load(_ c: Int) {
        if c != nextChunk {
            if nextChunk >= 0 && c > nextChunk && c - nextChunk <= 3 {
                var k = nextChunk
                while k < c { store(k, readChunk(k)); k += 1 }      // read through the chunks in between
            } else {
                restart(at: c)
            }
        }
        store(c, readChunk(c))
    }

    private func store(_ c: Int, _ dict: [Int: CVPixelBuffer]) {
        chunks[c] = dict
        lru.removeAll { $0 == c }
        lru.append(c)
        // Drop the oldest chunks past the ring size, or early when the system is running low on memory.
        while lru.count > lruCap || (lru.count > 3 && os_proc_available_memory() < 350_000_000) { chunks[lru.removeFirst()] = nil }
    }

    private func restart(at c: Int) {
        reader?.cancelReading()
        reader = nil; output = nil; pending = nil; nextChunk = -1
        guard let r = try? AVAssetReader(asset: asset) else { return }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        out.alwaysCopiesSampleData = false
        let start = max(t0, t0 + (Double(c * chunk) - 0.5) / fps)
        r.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 60000), duration: .positiveInfinity)
        r.add(out)
        guard r.startReading() else { return }
        reader = r; output = out; nextChunk = c
    }

    /// Reads the frames of chunk c from the running reader (which must be positioned at c).
    private func readChunk(_ c: Int) -> [Int: CVPixelBuffer] {
        var dict: [Int: CVPixelBuffer] = [:]
        let first = c * chunk, last = min(total - 1, first + chunk - 1)
        guard let out = output, let pool = pool else { nextChunk = -1; return dict }
        func accept(_ idx: Int, _ pb: CVPixelBuffer) {
            guard idx >= first && idx <= last else { return }
            var copy: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &copy)
            if let copy = copy { copyPixels(pb, copy); dict[idx] = copy; decoded += 1; if !seen.insert(idx).inserted { redecoded += 1 } }
        }
        if let p = pending {
            pending = nil
            if p.idx > last { pending = p; nextChunk = c + 1; return dict }
            accept(p.idx, p.buf)
        }
        while let sb = out.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            let idx = Int(((CMSampleBufferGetPresentationTimeStamp(sb).seconds - t0) * fps).rounded())
            if idx > last { pending = (idx, pb); break }
            accept(idx, pb)
        }
        nextChunk = c + 1
        return dict
    }
}

/// Apple Vision optical flow between two frames: a two-component float32 buffer (x, y pixel motion).
enum VisionFlow {
    static func flow(from a: CVPixelBuffer, to b: CVPixelBuffer, high: Bool) -> CVPixelBuffer? {
        let request = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: b, options: [:])
        request.computationAccuracy = high ? .high : .medium
        request.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float
        let handler = VNImageRequestHandler(cvPixelBuffer: a, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        return (request.results?.first as? VNPixelBufferObservation)?.pixelBuffer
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

    /// Equal-weight average of several frames (motion blur across the shutter).
    static func average(_ bufs: [CVPixelBuffer], into o: CVPixelBuffer) {
        guard !bufs.isEmpty else { return }
        var bases: [UnsafeMutableRawPointer] = [], strides: [Int] = []
        for b in bufs {
            CVPixelBufferLockBaseAddress(b, .readOnly)
            guard let base = CVPixelBufferGetBaseAddress(b) else { continue }
            bases.append(base); strides.append(CVPixelBufferGetBytesPerRow(b))
        }
        CVPixelBufferLockBaseAddress(o, [])
        defer {
            for b in bufs { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
            CVPixelBufferUnlockBaseAddress(o, [])
        }
        guard let bo = CVPixelBufferGetBaseAddress(o), !bases.isEmpty else { return }
        let h = CVPixelBufferGetHeight(o), rowBytes = CVPixelBufferGetWidth(o) * 4, so = CVPixelBufferGetBytesPerRow(o)
        let n = bases.count
        let inv = UInt32(65536 / n)
        DispatchQueue.concurrentPerform(iterations: h) { y in
            let po = bo.advanced(by: y * so).assumingMemoryBound(to: UInt8.self)
            var acc = [UInt16](repeating: 0, count: rowBytes)
            acc.withUnsafeMutableBufferPointer { a in
                for k in 0..<n {
                    let src = bases[k].advanced(by: y * strides[k]).assumingMemoryBound(to: UInt8.self)
                    for x in 0..<rowBytes { a[x] &+= UInt16(src[x]) }
                }
                for x in 0..<rowBytes { po[x] = UInt8(truncatingIfNeeded: (UInt32(a[x]) * inv + 32768) >> 16) }
            }
        }
    }
}

// Builds the output audio from the source PCM by following the same time map as the video, then feeds it to the writer.
/// Reverse plays the samples backwards, freezes are silent, speed changes resample (pitch follows speed).
private final class AudioFeeder {
    let input: AVAssetWriterInput
    private let pcm: [Float]           // interleaved stereo, 48 kHz
    private let mapper: SpeedCurveMapper
    private let sr = 48000.0
    private let totalFrames: Int
    private let blockFrames = 4800
    private var written = 0
    private var closed = false

    var finished: Bool { written >= totalFrames }
    var nextTime: Double { Double(written) / sr }

    init?(asset: AVAsset, mapper: SpeedCurveMapper, writer: AVAssetWriter) throws {
        guard let track = asset.tracks(withMediaType: .audio).first else { return nil }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2])
        reader.add(out)
        guard reader.startReading() else { return nil }
        var samples: [Float] = []
        while let sb = out.copyNextSampleBuffer() {
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            let n = CMBlockBufferGetDataLength(bb)
            var part = [Float](repeating: 0, count: n / 4)
            part.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: n, destination: $0.baseAddress!) }
            samples.append(contentsOf: part)
        }
        guard samples.count > 8 else { return nil }
        pcm = samples
        self.mapper = mapper
        totalFrames = Int(mapper.outputDuration * 48000)
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 2, AVSampleRateKey: 48000, AVEncoderBitRateKey: 192_000])
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
    }

    func pump(upTo limit: Double) {
        while !finished && input.isReadyForMoreMediaData && nextTime <= limit { appendBlock() }
        closeIfDone()
    }

    /// Once every audio block is written the input must be finished, otherwise the writer keeps holding video back waiting for more audio.
    private func closeIfDone() {
        if finished && !closed { closed = true; input.markAsFinished() }
    }

    func flush(_ check: () throws -> Void) rethrows {
        while !finished {
            while !input.isReadyForMoreMediaData { try check(); Thread.sleep(forTimeInterval: 0.004) }
            appendBlock()
        }
        closeIfDone()
    }

    private func appendBlock() {
        let n = min(blockFrames, totalFrames - written)
        let srcFrames = pcm.count / 2
        var out = [Float](repeating: 0, count: n * 2)
        let hop = 32
        var i = 0
        var tau0 = mapper.sourceTime(atOutputTime: Double(written) / sr)
        while i < n {
            let len = min(hop, n - i)
            let tau1 = mapper.sourceTime(atOutputTime: Double(written + i + hop) / sr)
            let advance = abs(tau1 - tau0) * sr / Double(hop)          // source samples per output sample
            if advance > 0.001 {
                for j in 0..<len {
                    let pos = (tau0 + (tau1 - tau0) * Double(j) / Double(hop)) * sr
                    let i0 = Int(pos.rounded(.down))
                    guard i0 >= 0 && i0 + 1 < srcFrames else { continue }
                    let f = Float(pos - Double(i0))
                    out[(i + j) * 2] = pcm[i0 * 2] * (1 - f) + pcm[(i0 + 1) * 2] * f
                    out[(i + j) * 2 + 1] = pcm[i0 * 2 + 1] * (1 - f) + pcm[(i0 + 1) * 2 + 1] * f
                }
            }
            tau0 = tau1
            i += hop
        }
        var asbd = AudioStreamBasicDescription(mSampleRate: sr, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
                                               mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var fd: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
        let bytes = n * 8
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: 0, blockBufferOut: &block)
        if let block = block, let fd = fd {
            out.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) }
            var sb: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: fd, sampleCount: n,
                                                                 presentationTimeStamp: CMTime(value: Int64(written), timescale: 48000),
                                                                 packetDescriptions: nil, sampleBufferOut: &sb)
            if let sb = sb { input.append(sb) }
        }
        written += n
    }
}

final class ExportJob: ObservableObject {
    @Published var progress = 0.0
    @Published var status = ""
    @Published var running = false
    @Published var resultURL: URL?
    @Published var errorText: String?
    @Published var summary = ""
    @Published var badge = ""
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

    /// Main thread. The curve and timeline are copied so later edits can't race the render.
    func start(url: URL, curve: SpeedCurve, timeline: Timeline, options: ExportOptions, qos: DispatchQoS.QoSClass = .userInitiated) {
        let snap = SpeedCurve(); snap.keys = curve.keys; snap.arcBlend = curve.arcBlend
        let tl = timeline.copy()
        running = true; resultURL = nil; errorText = nil; progress = 0; status = "Analyzing…"
        lock.lock(); cancelled = false; lock.unlock()
        DispatchQueue.global(qos: qos).async {
            do {
                let out = try self.run(url: url, curve: snap, timeline: tl, opts: options)
                DispatchQueue.main.async { self.resultURL = out; self.running = false; self.status = "Done" }
            } catch {
                DispatchQueue.main.async { self.errorText = "\(error.localizedDescription)\nLast step: \(ExportWatch.last)\n\(error)"; self.running = false }
            }
        }
    }

    private func run(url: URL, curve: SpeedCurve, timeline: Timeline, opts: ExportOptions) throws -> URL {
        var opts = opts
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else { throw ExportError(message: "No video track") }
        let duration = asset.duration.seconds
        let size = track.naturalSize
        let natW = Int(size.width), natH = Int(size.height)
        let pk = opts.previewMaxSide > 0 ? min(1.0, Double(opts.previewMaxSide) / Double(max(natW, natH, 1))) : 1.0
        let w = pk < 1 ? max(2, Int(Double(natW) * pk) / 2 * 2) : natW
        let h = pk < 1 ? max(2, Int(Double(natH) * pk) / 2 * 2) : natH

        // Pass 1: tiny luma signatures for scene cuts and duplicate frames.
        let analysis = FrameAnalysis(cutThreshold: opts.cutSensitivity, dupThreshold: opts.precut ? max(opts.dupThreshold, 0.006) : opts.dupThreshold)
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
        let rawFPS = opts.outputFPS > 0 ? opts.outputFPS : (opts.outputFPS < 0 ? srcFPS * -opts.outputFPS : srcFPS)
        // Phone clips often report an odd average rate (29.56 fps); a 2x of that is 59.1 fps. Snap to the nearby standard rate.
        let outFPS = [24.0, 25, 30, 48, 50, 60, 90, 120, 240].first { abs($0 - rawFPS) / $0 < 0.02 } ?? rawFPS
        let mapper = SpeedCurveMapper(curve: curve, timeline: timeline, sourceDuration: duration, sourceFPS: srcFPS, outputFPS: outFPS, speedScale: opts.speedScale, trimTail: opts.trimTail, maxHold: opts.trimTail ? opts.maxHold : 0)
        let total = mapper.outputFrameCount
        // Live preview window: the output frames around the playhead, picked with the same time map the export uses.
        var n0 = 0, n1 = total
        if let c = opts.previewCenter {
            let target = c * duration
            var best = 0, bestD = Double.infinity
            for k in 0..<total {
                let d = abs(mapper.sample(k).sourceTime - target)
                if d < bestD { bestD = d; best = k }
            }
            let span = max(2, Int(opts.previewSeconds * outFPS))
            n0 = max(0, min(best - span / 4, total - span))
            n1 = min(total, n0 + span)
        }
        let count = max(1, n1 - n0)
        let shutter = opts.shutterAngle / 360
        // Anime is drawn on 2s/3s: each drawing is held for 2-3 source frames. Interpolating every source interval on its own then moves
        // only during every other interval, which looks like stutter. When many frames are held, interpolate drawing to drawing instead.
        let heldRatio = analysis.heldFrameRatio
        if opts.autoModel { opts.mode = .rife }
        let useDedupe = opts.dedupe || (opts.precut && heldRatio > 0.05) || (opts.autoDedupe && heldRatio > 0.2)
        // What the time map really does, so a curve that has no effect shows up in the export summary.
        var minSpeed = Double.infinity, maxSpeed = 0.0
        var probe = 0
        while probe + 6 < total {
            let sp = abs(mapper.sample(probe + 6).sourceTime - mapper.sample(probe).sourceTime) / (6.0 / outFPS)
            minSpeed = min(minSpeed, sp); maxSpeed = max(maxSpeed, sp)
            probe += 6
        }
        if !minSpeed.isFinite { minSpeed = 1; maxSpeed = 1 }
        let curveOn = timeline.pieces.contains { $0.ease != nil }
        post(0.05, "Time map: \(String(format: "%.1f", duration))s → \(String(format: "%.1f", mapper.outputDuration))s, \(count) frames to render, speed \(String(format: "%.2f", minSpeed))–\(String(format: "%.2f", maxSpeed))× · pieces: \(timeline.describe())")

        var rife: RIFEInterpolator?
        var note = ""
        let full = opts.previewCenter == nil
        if full, let d = UserDefaults.standard.string(forKey: ExportWatch.key) { note = " · last export died at \(d)" }
        let watch = full ? ExportWatch(report: { m in DispatchQueue.main.async { self.status = m } }) : nil
        defer { watch?.finish() }
        watch?.mark("loading model")
        if opts.mode == .rife || opts.mode == .anime {
            // Models are found by content anywhere under Models/, so folder layout does not matter.
            let dir = Bundle.main.resourceURL!.appendingPathComponent("Models").path
            do {
                rife = try RIFEInterpolator(model: RIFEModelKind(rawValue: opts.mode == .anime ? 1 : 0)!, directory: dir, useGPU: opts.useGPU && RIFEInterpolator.gpuAvailable())
                // RIFE cost is per output frame and grows with the pixel count, and slow-mo needs one run for EVERY output frame.
                // Work size is chosen from the frame size: Max = full, Balanced = about 1 MP of flow work, Fast = about a quarter of that.
                let mp = Double(w * h) / 1_000_000
                let balancedDiv = mp > 1.2 ? 2 : 1
                let fastDiv = mp > 3.0 ? 4 : (mp > 0.5 ? 2 : 1)
                rife?.flowDivisor = 1        // always full-resolution flow
                if opts.mode == .rife { try RIFEIntegrity.verify() }
                // Anime line art: on the GPU the networks keep full size on Balanced, so ink lines are not rescaled and softened.
                if opts.mode == .anime, opts.useGPU, RIFEInterpolator.gpuAvailable(), opts.quality == .balanced { rife?.flowDivisor = 1 }
                // Anime model: every grid frame is one network run. 3 levels = up to 7 runs per pair, so only Max pays for it.
                rife?.animeDepth = opts.quality == .max ? 3 : 2
            } catch {
                throw ExportError(message: "\(error.localizedDescription). Export stopped instead of blending.")
            }
        }

        // Count the frames that will really need synthesis, so the time estimate is accurate.
        var synthTotal = 0
        var countedPlan: FramePlan?
        var blurNeeded = 0
        for n in n0..<n1 {
            let s = mapper.sample(n)
            let p = opts.held(s.sourcePos, analysis.frameCount) ?? analysis.plan(position: s.sourcePos, dedupe: useDedupe, sceneCuts: opts.sceneCuts, holdSwaps: opts.holdSwaps)
            let st = abs(mapper.sample(n + 1).sourcePos - s.sourcePos)
            if opts.motionBlur && st > 0.02 { blurNeeded += 1 }
            if !p.needsInterpolation || (opts.aiOnlyWhenSlow && st >= 0.999) { countedPlan = nil; continue }
            if countedPlan != p { synthTotal += 1 }
            countedPlan = p
        }

        // Writer
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent(opts.previewCenter != nil ? "TimeRampPreview-\(UUID().uuidString).mp4" : "TimeRamp-\(Int(Date().timeIntervalSince1970)).mp4")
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
        // Strict constant frame rate: integer timestamps on a fixed track timescale, so no frame is rounded early or late.
        let fpsTimescale = Int32(max(1, (outFPS * 1000).rounded()))
        input.mediaTimeScale = fpsTimescale
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        writer.add(input)
        let audio: AudioFeeder? = opts.includeAudio ? (try? AudioFeeder(asset: asset, mapper: mapper, writer: writer)) : nil
        guard writer.startWriting() else { throw writer.error ?? ExportError(message: "Cannot start writer") }
        writer.startSession(atSourceTime: .zero)

        // Own output pool: never depend on the writer's pool, which can be nil.
        guard let outPool = makePool(w, h) else { throw ExportError(message: "Could not create frame pool") }

        // Forward-only plain edits decode in one pass; reverse, freeze and motion blur need any-order access.
        let frames: FrameSource
        if !timeline.isTrivial || opts.previewCenter != nil {
            frames = RandomAccessFrames(asset: asset, track: track, fps: srcFPS, total: analysis.frameCount, width: w, height: h, budget: min(Int(Double(os_proc_available_memory()) * 0.7), 1_600_000_000))
        } else {
            frames = try SequentialFrames(asset: asset, track: track)
        }
        let began = Date()
        var rifeFailed = false
        var rifeError = ""
        var snapped = 0, auditSaved = 0, redrawHolds = 0, redone = 0
        let auditContext = CIContext()
        CutAudit.reset()
        DispatchQueue.main.async { self.badge = "" }
        var aiFrames = 0, blendFrames = 0, heldFrames = 0, blurFrames = 0
        var synthDone = 0
        var synthSeconds = 0.0
        var lastPlan: FramePlan?
        var lastBuf: CVPixelBuffer?
        var blurSign: Float?
        var blurAttempts = 0
        var flowFrames = 0
        var panFrames = 0
        var ipPan = false
        var panKey: Int64 = -1
        var panHit = false
        var ipKey: Int64 = -1
        var ipAB: CVPixelBuffer?
        var ipBA: CVPixelBuffer?
        var ipSign: Float = 1
        var blurSeconds = 0.0
        var flowKey: Int64 = -1
        var flowBuf: CVPixelBuffer?
        var scaledCache: [Int: CVPixelBuffer] = [:]
        // Flow size follows quality. Flow at 480 px and below smears thin line art into wobble; Max uses near full size.
        let flowSide = opts.blurHD ? 1280 : (opts.quality == .max ? 960 : (opts.quality == .balanced ? 640 : 480))
        let flowHigh = opts.blurHD                      // Vision's high accuracy is several times slower; only HD flow asks for it
        let panScaler = Downscaler(srcW: w, srcH: h, maxSide: 320)
        let scaler = Downscaler(srcW: w, srcH: h, maxSide: flowSide)

        func newOutBuffer() -> CVPixelBuffer? {
            var dst: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, outPool, &dst)
            return dst
        }
        func scaledFrame(_ idx: Int, _ buf: CVPixelBuffer) -> CVPixelBuffer {
            if let hit = scaledCache[idx] { return hit }
            let out = scaler.scaled(buf) ?? buf
            scaledCache[idx] = out
            if scaledCache.count > 6 {
                let stale = scaledCache.keys.filter { abs($0 - idx) > 3 }
                for k in stale { scaledCache[k] = nil }
            }
            return out
        }

        // Flow A->B and B->A for one source pair, computed once on small copies and reused for every output frame in the pair.
        var flowSeconds = 0.0
        var guardFrames = 0
        var peakMB = 0
        let warpTool = WarpGuard()
        var guardBad = 0, guardAll = 0
        let ramGrantedMB = os_proc_available_memory() / 1_048_576
        var occlSum = 0.0, occFrames = 0
        func timed<T>(_ work: () -> T) -> T { let t0 = Date(); defer { flowSeconds += Date().timeIntervalSince(t0) }; return work() }
        func loadPairFlows(_ ia: Int, _ fa: CVPixelBuffer, _ ib: Int, _ fb: CVPixelBuffer) {
            let key = (Int64(ia) << 32) | Int64(ib)
            if key == ipKey { return }
            ipKey = key
            let sa = scaledFrame(ia, fa)
            let sb = scaledFrame(ib, fb)
            ipAB = timed { VisionFlow.flow(from: sa, to: sb, high: flowHigh) }
            ipBA = timed { VisionFlow.flow(from: sb, to: sa, high: flowHigh) }
            ipPan = false
            if let f = ipAB {
                ipSign = MotionBlurKit.flowSign(fromA: sa, b: sb, flow: f)
                var gx: Float = 0, gy: Float = 0, cov: Float = 0
                if MotionBlurKit.globalMotion(f, x: &gx, y: &gy, coverage: &cov) {
                    // A real camera move that nearly every pixel follows: treat the pair as a rigid pan.
                    ipPan = cov >= 0.8 && (gx * gx + gy * gy).squareRoot() >= 0.004 * Float(CVPixelBufferGetWidth(f))
                }
            }
        }

        for n in n0..<n1 {
          try autoreleasepool { () throws -> Void in     // free each frame's temporaries now, not at the end of the export
            try checkCancel()
            watch?.mark("frame \(n - n0 + 1): decode")
            let s = mapper.sample(n)
            var decodeSeconds = 0.0, aiSeconds = 0.0
            flowSeconds = 0
            var plan = opts.held(s.sourcePos, analysis.frameCount) ?? analysis.plan(position: s.sourcePos, dedupe: useDedupe, sceneCuts: opts.sceneCuts, holdSwaps: opts.holdSwaps)
            if plan.held { guardFrames += 1 }
            peakMB = max(peakMB, footprintMB())
            // Source frames advanced per output frame (absolute: reverse counts too). About 1 or more means every output frame lands on a new source frame.
            let signedStep = mapper.sample(n + 1).sourcePos - s.sourcePos
            let step = abs(signedStep)
            if plan.needsInterpolation && opts.aiOnlyWhenSlow && step >= 0.999 {
                let pick = plan.t < 0.5 ? plan.a : plan.b
                plan = FramePlan(a: pick, b: pick, t: 0)
            }

            // Motion blur runs on EVERY moving frame (slow-mo, 1x, speed-ups, reverse), on top of whatever frame the plan produced.
            // Its length follows the speed: step source frames per output frame x shutter.
            let wantBlur = opts.motionBlur && step > 0.02
            let dir = signedStep >= 0 ? 1 : -1
            let c = min(max(Int(s.sourcePos.rounded()), 0), analysis.frameCount - 1)
            let nb = min(max(c + dir, 0), analysis.frameCount - 1)
            var need: [Int] = [plan.a, plan.b]
            if wantBlur && c != nb { need.append(c); need.append(nb) }
            let decodeStart = Date()
            let bufs = frames.frames(Array(Set(need)).sorted())
            decodeSeconds = Date().timeIntervalSince(decodeStart)

            guard let fa = bufs[plan.a] else { throw ExportError(message: "Decode failed at frame \(plan.a)") }
            var outBuf: CVPixelBuffer = fa
            if plan.needsInterpolation, let lp = lastPlan, lp == plan, let lb = lastBuf {
                outBuf = lb                       // same pair and time as the previous frame (freeze): reuse it
                heldFrames += 1
            } else if plan.needsInterpolation {
                guard let fb = bufs[plan.b] else { throw ExportError(message: "Decode failed at frame \(plan.b)") }
                guard let dstBuf = newOutBuffer() else { throw ExportError(message: "Could not allocate an output frame") }
                var done = false
                watch?.mark("frame \(n - n0 + 1): synthesis, source \(plan.a)-\(plan.b) t=\(plan.t)")
                let synthStart = Date()
                let flowBefore = flowFrames
                if opts.panLock && (opts.mode == .rife || opts.mode == .anime) {
                    // Camera pans: RIFE re-draws the picture and bends thin lines. When the whole frame moves together, shift it rigidly instead.
                    // Finding out is cheap (one 320 px flow per source pair, cached); the full-size flows are only computed for real pans.
                    let pkey = (Int64(plan.a) << 32) | Int64(plan.b)
                    if pkey != panKey {
                        panKey = pkey
                        panHit = false
                        if let sa = panScaler.scaled(fa), let sb = panScaler.scaled(fb), let f = timed({ VisionFlow.flow(from: sa, to: sb, high: false) }) {
                            var gx: Float = 0, gy: Float = 0, cov: Float = 0
                            if MotionBlurKit.globalMotion(f, x: &gx, y: &gy, coverage: &cov) {
                                panHit = cov >= 0.8 && (gx * gx + gy * gy).squareRoot() >= 0.004 * Float(CVPixelBufferGetWidth(f))
                            }
                        }
                    }
                    if panHit { loadPairFlows(plan.a, fa, plan.b, fb) }
                    if panHit, ipPan, let f1 = ipAB, let f2 = ipBA,
                       MotionBlurKit.interpolate(fa, b: fb, flowAB: f1, flowBA: f2, sign: ipSign, t: Float(plan.t), smooth: Float(opts.flowSmooth), edge: Float(opts.flowEdge), output: dstBuf) {
                        done = true
                        panFrames += 1
                    }
                }
                if !done, let r = rife, !rifeFailed {
                    r.pairKey = (Int64(plan.a) << 32) | Int64(plan.b)
                    do {
                        try r.interpolateScaled(from: fa, to: fb, t: plan.t, output: dstBuf); done = true; aiFrames += 1
                        if opts.warpGuard {
                            var g = warpTool.apply(synth: dstBuf, a: fa, b: fb, t: Double(plan.t), key: (plan.a, plan.b))
                            // Poor frame: rebuild it in two smaller steps and keep whichever attempt scores better
                            if opts.redoBad && g.1 > 0 && Double(g.0) / Double(g.1) > 0.04, let mid = newOutBuffer(), let again = newOutBuffer() {
                                r.pairKey = -Int64(n * 2 + 1)
                                try r.interpolateScaled(from: fa, to: fb, t: 0.5, output: mid)
                                r.pairKey = -Int64(n * 2 + 2)
                                if plan.t < 0.5 { try r.interpolateScaled(from: fa, to: mid, t: plan.t * 2, output: again) }
                                else { try r.interpolateScaled(from: mid, to: fb, t: plan.t * 2 - 1, output: again) }
                                let second = warpTool.apply(synth: again, a: fa, b: fb, t: Double(plan.t), key: (plan.a, plan.b))
                                if second.0 < g.0 { Blender.blend(again, again, t: 0, into: dstBuf); g = second; redone += 1 }
                            }
                            guardBad += g.0; guardAll += g.1
                        }
                    }
                    catch { throw ExportError(message: "RIFE failed on frame \(n - n0 + 1): \(error.localizedDescription). Export stopped.") }
                }
                if !done && opts.mode == .flow {
                    // Pure optical-flow interpolation: flow once per source pair, then warp both neighbours.
                    loadPairFlows(plan.a, fa, plan.b, fb)
                    if let f1 = ipAB, let f2 = ipBA,
                       MotionBlurKit.interpolate(fa, b: fb, flowAB: f1, flowBA: f2, sign: ipSign, t: Float(plan.t), smooth: Float(opts.flowSmooth), edge: Float(opts.flowEdge), output: dstBuf) {
                        done = true
                        flowFrames += 1
                    }
                }
                if !done {
                    if opts.mode == .rife || opts.mode == .anime { throw ExportError(message: "AI produced no frame at \(n - n0 + 1). Export stopped.") }
                    Blender.blend(fa, fb, t: plan.t, into: dstBuf); blendFrames += 1
                }
                outBuf = dstBuf
                synthDone += 1
                aiSeconds = max(Date().timeIntervalSince(synthStart) - flowSeconds, 0)
                if flowFrames > flowBefore { occlSum += Double(MotionBlurKit.lastOcclusionRatio()); occFrames += 1 }
                synthSeconds += Date().timeIntervalSince(synthStart)
                lastPlan = plan
                lastBuf = dstBuf
            } else {
                heldFrames += 1
                lastPlan = nil
            }

            if wantBlur {
                blurAttempts += 1
                let blurStart = Date()
                // Never smear across a hard cut: the two frames are unrelated shots, so any flow between them is nonsense.
                let crossesCut = opts.sceneCuts && analysis.isCut[max(c, nb)]
                if c != nb, !crossesCut, let fc = bufs[c], let fn = bufs[nb] {
                    let key = (Int64(c) << 32) | Int64(nb)
                    if key != flowKey {
                        // New neighbour pair: one optical-flow pass on small copies. In slow-mo many output frames share a pair, so this runs once for all of them.
                        flowKey = key
                        let sa = scaledFrame(c, fc)
                        let sb = scaledFrame(nb, fn)
                        flowBuf = timed { VisionFlow.flow(from: sa, to: sb, high: flowHigh) }
                        if blurSign == nil, let fl = flowBuf { blurSign = MotionBlurKit.flowSign(fromA: sa, b: sb, flow: fl) }
                    }
                    if let fl = flowBuf, let blurred = newOutBuffer() {
                        let range: (Float, Float) = opts.blurDirection == .backward ? (-1, 0) : (opts.blurDirection == .forward ? (0, 1) : (-0.5, 0.5))
                        if MotionBlurKit.blur(outBuf, flow: fl, sign: blurSign ?? 1, span: Float(step * shutter), from: range.0, to: range.1, output: blurred) {
                            outBuf = blurred
                            blurFrames += 1
                        }
                    }
                }
                blurSeconds += Date().timeIntervalSince(blurStart)
            }
            watch?.mark("frame \(n - n0 + 1): writer")
            let waitStart = Date()
            while !input.isReadyForMoreMediaData {
                try checkCancel()
                if writer.status != .writing { throw writer.error ?? ExportError(message: "Writer stopped at frame \(n - n0 + 1)") }
                if Date().timeIntervalSince(waitStart) > 30 { throw ExportError(message: "Writer stalled at frame \(n - n0 + 1), audio at \(audio?.nextTime ?? -1)s") }
                audio?.pump(upTo: Double(n) / outFPS + 1 + min(Date().timeIntervalSince(waitStart) * 2, 30))
                Thread.sleep(forTimeInterval: 0.004)
            }
            let pts = CMTime(value: Int64(n - n0) * 1000, timescale: fpsTimescale)    // exactly frameIndex / outFPS
            if opts.auditCuts && auditSaved < 120 {
                let lo = max(0, plan.a - 2), hi = min(analysis.frameCount - 1, plan.b + 2)
                if lo <= hi && (lo...hi).contains(where: { analysis.isCut[$0] }) {
                    CutAudit.save(outBuf, name: String(format: "%06d-src%d-%@", n - n0, plan.a, plan.needsInterpolation ? "ai" : "real"), context: auditContext)
                    auditSaved += 1
                }
            }
            if !adaptor.append(outBuf, withPresentationTime: pts) { throw writer.error ?? ExportError(message: "Write failed") }
            audio?.pump(upTo: Double(n) / outFPS + 0.5)

            if n % 2 == 0 {
                let frac = Double(n - n0 + 1) / Double(count)
                let perSynth = synthDone > 0 ? synthSeconds / Double(synthDone) : 0
                let perBlur = blurAttempts > 0 ? blurSeconds / Double(blurAttempts) : 0
                let eta = Int(perSynth * Double(max(synthTotal - synthDone, 0)) + perBlur * Double(max(blurNeeded - blurAttempts, 0)))
                let haveRate = synthDone > 0 || blurAttempts > 0
                let etaText = haveRate ? (eta >= 90 ? " · ~\(eta / 60) min left" : " · ~\(eta)s left") : ""
                let blurText = opts.motionBlur ? " · \(blurAttempts)/\(blurNeeded) blurred" : ""
                post(0.1 + 0.9 * frac, "Frame \(n - n0 + 1)/\(count) · \(synthDone)/\(synthTotal) synthesized\(blurText)\(etaText)\(note)\(rifeFailed ? " · RIFE failed, blending" : "")\n" + String(format: "decode %.2fs · flow %.2fs · AI %.2fs · write %.2fs", decodeSeconds, flowSeconds, aiSeconds, Date().timeIntervalSince(waitStart)) + ((rife?.lastTiming ?? "").isEmpty ? "" : "\n" + (rife?.lastTiming ?? "")))
            }
          }
        }
        watch?.mark("finishing the file")
        input.markAsFinished()
        try audio?.flush {
            try checkCancel()
            if writer.status != .writing { throw writer.error ?? ExportError(message: "Writer stopped while writing audio") }
        }
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        guard writer.status == .completed else { throw writer.error ?? ExportError(message: "Export failed") }
        var trimmed = (url: outURL, removed: 0)
        if opts.cutStill { trimmed = try StillCutter.cut(outURL) }
        var summaryText = "\(aiFrames) AI frames, \(panFrames) pan-locked frames, \(flowFrames) optical-flow frames, \(blendFrames) blended, \(heldFrames) original (\(guardFrames) held at flashes / fast swaps)"
        if opts.motionBlur { summaryText += " · motion blur on \(blurFrames) frames (applied on top)" }
        if opts.motionBlur && blurFrames == 0 { summaryText += " · blur did not run: no motion found or optical flow failed" }
        if aiFrames + panFrames + flowFrames + blendFrames + blurFrames == 0 {
            summaryText += " · Nothing needed synthesis (speed 1x, frame rate unchanged). Slow the graph, pick 2x/4x/60, or turn on De-duplicate for anime on 2s."
        }
        if useDedupe && !opts.dedupe { summaryText += " · \(Int(heldRatio * 100))% held frames (anime on 2s/3s): de-duplicated automatically" }
        let tmOut = String(format: "%.1f", mapper.outputDuration), tmIn = String(format: "%.1f", duration)
        let tmLo = String(format: "%.2f", minSpeed), tmHi = String(format: "%.2f", maxSpeed)
        summaryText += " · timing \(tmIn)s → \(tmOut)s, speed \(tmLo)–\(tmHi)×" + (curveOn ? " (curve on)" : "")
        summaryText += opts.includeAudio ? (audio != nil ? " · audio on" : " · no audio track") : " · audio off"
        if rifeFailed { summaryText += " · AI failed: \(rifeError)" }
        if synthDone > 0 { summaryText += String(format: " · %.2f s per synthesized frame, %@", synthSeconds / Double(synthDone), opts.useGPU && RIFEInterpolator.gpuAvailable() ? "GPU" : "CPU") }
        summaryText += String(format: " · tail hold %.2fs%@ · curve arc %d%%", mapper.tailHold, mapper.tailTrimmed > 0 ? String(format: " (trimmed %.2fs)", mapper.tailTrimmed) : "", Int(curve.arcBlend * 100))
        summaryText += " · \(opts.mode) \(opts.useGPU && RIFEInterpolator.gpuAvailable() ? (opts.mode == .anime ? "GPU fp16" : "GPU fp32") : "CPU fp32") · work 1/\(rife?.flowDivisor ?? 1) · guards flash+swap \(opts.sceneCuts ? "on" : "off")"
        let ramInfo: String = { if let ra = frames as? RandomAccessFrames { return " · RAM granted \(ramGrantedMB) MB, frame cache \(ra.ringFrames) frames / \(ra.cacheBytes / 1_048_576) MB, decoded \(ra.decoded), re-decoded \(ra.redecoded)" }; return " · RAM granted \(ramGrantedMB) MB, streaming decode" }()
        summaryText += " · cuts \(analysis.isCut.filter { $0 }.count), fast swaps \(analysis.isSwap.filter { $0 }.count)\(ramInfo) · peak RAM \(peakMB) MB · occlusion \(occFrames > 0 ? String(format: "%.1f%%", occlSum / Double(occFrames) * 100) : "n/a")"
        if mapper.holdsCut > 0 { summaryText += String(format: " · %d long holds cut (-%.2fs)", mapper.holdsCut, mapper.holdRemoved) }
        if mapper.headTrimmed > 0 { summaryText += String(format: " · start freeze trimmed %.2fs", mapper.headTrimmed) }
        summaryText += " · dead frames \(Int((heldRatio * 100).rounded()))% \(useDedupe ? "stripped before interpolation" : "kept")"
        if guardAll > 0 { summaryText += String(format: " · warp guard replaced %.1f%% of AI blocks", Double(guardBad) / Double(guardAll) * 100) }
        summaryText += note
        summaryText += " · \(redone) frames redone · \(trimmed.removed) still frames cut"
        let device = opts.useGPU && RIFEInterpolator.gpuAvailable() ? "GPU" : "CPU"
        let engineName = opts.mode == .rife ? "RIFE 4.25" : "\(opts.mode)"
        let status = "\(engineName) · \(device) · \(guardFrames) cut/flash holds · \(redrawHolds) redraw holds · Warp guard: \(guardBad) blocks, \(snapped) whole frames snapped"
        DispatchQueue.main.async { self.badge = status }
        DispatchQueue.main.async { self.summary = summaryText }
        return trimmed.url
    }
}

extension ExportOptions {
    /// Inside a hold range the nearest real frame is used as is.
    func held(_ position: Double, _ count: Int) -> FramePlan? {
        let where_ = position / Double(max(1, count - 1))
        guard holds.contains(where: { $0.contains(where_) }) else { return nil }
        let i = min(max(Int(position.rounded()), 0), count - 1)
        return FramePlan(a: i, b: i, t: 0, held: true)
    }
}
