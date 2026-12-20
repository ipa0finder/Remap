import Foundation
import CoreVideo

/// a == b or t == 0 means "emit frame a untouched" (no AI run). Otherwise synthesize time t between a and b.
struct FramePlan: Equatable {
    let a: Int
    let b: Int
    let t: Float
    var held = false          // true when a flash / cut / fast-swap guard forced this hold
    var needsInterpolation: Bool { a != b && t > 0 }
}

/// Feed frames in source order via append(signature:). Detects scene cuts and held (duplicate) frames,
/// then plans, for each fractional source position, which two frames to blend and at what t.
final class FrameAnalysis {
    static let sigW = 64, sigH = 36
    var cutThreshold: Double   // mean luma delta (0...1) above which a frame starts a new scene
    var dupThreshold: Double   // mean luma delta below which a frame counts as a held duplicate
    var histThreshold = 0.25   // luma histogram distance a real cut must also exceed (fast motion changes pixels, not the histogram)
    private(set) var isCut: [Bool] = []
    private(set) var isSwap: [Bool] = []   // drawing swap too fast to interpolate: hold instead of morphing (doubled arms, smeared claws)
    var swapFactor = 1.3                    // x the cut threshold
    private(set) var runStart: [Int] = []
    private(set) var nextRun: [Int] = []
    private var sigs: [[UInt8]] = []
    private var hists: [[Float]] = []

    init(cutThreshold: Double = 0.15, dupThreshold: Double = 0.004) {
        self.cutThreshold = cutThreshold
        self.dupThreshold = dupThreshold
    }

    var frameCount: Int { sigs.count }

    func append(signature s: [UInt8]) {
        let i = sigs.count
        if i == 0 {
            isCut.append(false); isSwap.append(false); runStart.append(0)
        } else {
            let d = Self.meanAbsDiff(sigs[i - 1], s)
            let hd = Self.histDistance(hists[i - 1], Self.histogram(s))
            // A cut changes pixels AND the overall tone distribution. Fast motion and whip pans change pixels but keep the histogram.
            // A huge pixel change is a cut regardless (hard flash, inversion).
            // Flash: average brightness jumps into or out of near-white / near-black. Hold it, never morph across it.
            let m0 = sigs[i - 1].reduce(0) { $0 + Int($1) } / max(sigs[i - 1].count, 1)
            let m1 = s.reduce(0) { $0 + Int($1) } / max(s.count, 1)
            let flash = (abs(m1 - m0) > 45 && d > cutThreshold * 1.6) || (abs(m1 - m0) > 60 && (max(m0, m1) > 215 || min(m0, m1) < 25))
            let cut = flash || (d > cutThreshold && hd > histThreshold) || d > cutThreshold * 2.5
            // A duplicate must match the first frame of its run, not just its neighbour. Comparing neighbours only lets a slow drift
            // chain into one long "hold" that freezes and then jumps.
            let d0 = Self.meanAbsDiff(sigs[runStart[i - 1]], s)
            let dup = !cut && d < dupThreshold && d0 < dupThreshold * 1.5
            isCut.append(cut)
            isSwap.append(!cut && d > cutThreshold * swapFactor)
            runStart.append(dup ? runStart[i - 1] : i)
        }
        sigs.append(s)
        hists.append(Self.histogram(s))
    }

    /// Share of frames that are held copies of the previous frame. Anime drawn on 2s/3s sits around 0.33 to 0.67.
    var heldFrameRatio: Double {
        guard frameCount > 1 else { return 0 }
        var held = 0
        for i in 1..<frameCount where runStart[i] != i { held += 1 }
        return Double(held) / Double(frameCount - 1)
    }

    /// Call once after the last append.
    func finish() {
        let n = sigs.count
        nextRun = [Int](repeating: n, count: n)
        var nxt = n
        for i in stride(from: n - 1, through: 0, by: -1) {
            nextRun[i] = nxt
            if runStart[i] == i { nxt = i }
        }
    }

    func plan(position pos: Double, dedupe: Bool, sceneCuts: Bool, holdSwaps: Bool = false, snap: Double = 0.03) -> FramePlan {
        let last = frameCount - 1
        guard last >= 0 else { return FramePlan(a: 0, b: 0, t: 0) }
        let p = min(max(pos, 0), Double(last))
        let i0 = Int(p.rounded(.down))
        if i0 >= last { return FramePlan(a: last, b: last, t: 0) }
        var a = i0, b = i0 + 1, t = p - Double(i0)
        if dedupe {
            a = runStart[i0]; b = nextRun[i0]
            if b >= frameCount { return FramePlan(a: a, b: a, t: 0) }
            t = (p - Double(a)) / Double(b - a)
        }
        if sceneCuts && (isCut[b] || (holdSwaps && isSwap[b])) { return FramePlan(a: a, b: a, t: 0, held: true) }
        if t < snap { return FramePlan(a: a, b: a, t: 0) }
        if t > 1 - snap { return FramePlan(a: b, b: b, t: 0) }
        return FramePlan(a: a, b: b, t: Float(t))
    }

    /// 32-bin luma histogram, normalized to sum 1.
    static func histogram(_ s: [UInt8]) -> [Float] {
        var h = [Float](repeating: 0, count: 32)
        guard !s.isEmpty else { return h }
        for v in s { h[Int(v) >> 3] += 1 }
        let inv = 1 / Float(s.count)
        for i in 0..<32 { h[i] *= inv }
        return h
    }

    /// Total-variation distance between two normalized histograms, 0...1.
    static func histDistance(_ a: [Float], _ b: [Float]) -> Double {
        var sum: Float = 0
        for i in 0..<min(a.count, b.count) { sum += abs(a[i] - b[i]) }
        return Double(sum) * 0.5
    }

    static func meanAbsDiff(_ a: [UInt8], _ b: [UInt8]) -> Double {
        let n = min(a.count, b.count)
        guard n > 0 else { return 0 }
        var sum = 0
        for i in 0..<n { sum += abs(Int(a[i]) - Int(b[i])) }
        return Double(sum) / Double(n * 255)
    }

    /// 64x36 luma thumbnail of a 32BGRA pixel buffer.
    static func signature(of pb: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return [] }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let p = base.assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 0, count: sigW * sigH)
        for y in 0..<sigH {
            let sy = min(h - 1, (y * h + h / 2) / sigH)
            for x in 0..<sigW {
                let sx = min(w - 1, (x * w + w / 2) / sigW)
                let o = sy * bpr + sx * 4
                out[y * sigW + x] = UInt8((Int(p[o + 2]) * 77 + Int(p[o + 1]) * 150 + Int(p[o]) * 29) >> 8)
            }
        }
        return out
    }
}
