import Foundation

struct RemapSample {
    let outputIndex: Int
    let sourceTime: Double   // seconds into the source clip
    let sourcePos: Double    // fractional source frame index (sourceTime * sourceFPS)
}

/// Turns the speed graph plus the split/reverse/freeze pieces into an exact source timestamp for every output frame.
/// Inside a play piece, output time is the integral of 1/speed along the source position, inverted by table lookup,
/// so time never jumps or drifts when speed ramps. Reverse pieces walk the same path backwards; freezes hold one position.
final class SpeedCurveMapper {
    let sourceDuration: Double, sourceFPS: Double, outputFPS: Double
    private(set) var outputDuration: Double = 0
    private(set) var outputFrameCount: Int = 1
    private(set) var tailHold = 0.0        // seconds at the end that no longer move the picture (after trimming)
    private(set) var tailTrimmed = 0.0     // seconds cut off by Trim dead tail
    private(set) var headTrimmed = 0.0     // seconds of start freeze cut off
    private var headOffset = 0.0
    private(set) var holdsCut = 0, holdRemoved = 0.0        // long holds shortened to the cap, and the seconds removed
    private var cutAt: [Double] = [], cutLen: [Double] = [] // removed intervals, in already-cut output time

    /// Output time with the removed holds put back, so the base time map is read at the right place.
    private func unCut(_ t: Double) -> Double {
        var r = t
        for (a, l) in zip(cutAt, cutLen) { if t >= a { r += l } else { break } }
        return r
    }
    private let arc: Double

    private struct Seg {
        let outStart: Double
        let play: Bool
        let a: Double, b: Double
        let cum: [Double]
        var ease: Ease? = nil
        var dur: Double = 0
    }
    private let stretch: Double      // export-only even slow-down of the whole edit (1 = none)
    private var segs: [Seg] = []
    private let steps = 2048

    /// Call on the main thread: the curve and pieces are snapshotted here, so the mapper is safe on worker queues.
    init(curve: SpeedCurve, timeline: Timeline, sourceDuration: Double, sourceFPS: Double, outputFPS: Double, speedScale: Double = 1, trimTail: Bool = false, maxHold: Double = 0) {
        stretch = 1 / max(speedScale, 0.01)
        arc = min(max(curve.arcBlend, 0), 1)
        self.sourceDuration = sourceDuration
        self.sourceFPS = sourceFPS
        self.outputFPS = outputFPS
        var t = 0.0
        var built: [Seg] = []
        for p in timeline.pieces {
            switch p.kind {
            case .freeze:
                guard p.seconds > 0 else { continue }
                built.append(Seg(outStart: t, play: false, a: p.from, b: p.from, cum: []))
                t += p.seconds
            case .play:
                let span = abs(p.to - p.from)
                guard span > 0 else { continue }
                if let e = p.ease {
                    let dur = p.seconds > 0 ? p.seconds : sourceDuration * span
                    built.append(Seg(outStart: t, play: true, a: p.from, b: p.to, cum: [], ease: e, dur: dur))
                    t += dur
                    continue
                }
                var c = [0.0]
                c.reserveCapacity(steps + 1)
                let dt = sourceDuration * span / Double(steps)
                for k in 0..<steps {
                    let s = (Double(k) + 0.5) / Double(steps)
                    c.append(c[k] + dt / curve.speed(at: p.from + (p.to - p.from) * s))
                }
                built.append(Seg(outStart: t, play: true, a: p.from, b: p.to, cum: c))
                t += c[steps]
            }
        }
        if built.isEmpty { built.append(Seg(outStart: 0, play: false, a: 0, b: 0, cum: [])) }
        segs = built
        outputDuration = t * stretch
        // Long holds: whenever the picture stays put for longer than maxHold (less than half a source frame of travel since the
        // hold began), the rest of that hold is cut out so the clip keeps moving. Skipped when the edit has a freeze you added.
        if maxHold > 0, built.allSatisfy({ $0.play }) {
            let step = 1.0 / 120, tol = 0.5 / sourceFPS, raw = outputDuration
            var runStart = 0.0, runSrc = sourceTime(atOutputTime: 0), T = step, removed = 0.0
            var at: [Double] = [], len: [Double] = []
            while T <= raw + step {
                let s = sourceTime(atOutputTime: min(T, raw))
                let moved = abs(s - runSrc) > tol
                if moved || T + step > raw + step {
                    let end = moved ? T - step : min(T, raw)
                    if end - runStart > maxHold + 0.05 {
                        let cut = end - runStart - maxHold
                        at.append(runStart + maxHold - removed); len.append(cut); removed += cut
                    }
                    runStart = T; runSrc = s
                }
                T += step
            }
            cutAt = at; cutLen = len; holdsCut = at.count; holdRemoved = removed
            outputDuration -= removed
        }
        // Dead tail: the end of a play piece where the picture moves less than one source frame in total.
        if let last = built.last, last.play {
            let end = sourceTime(atOutputTime: outputDuration), tol = 1 / sourceFPS, step = 1.0 / 120
            var T = outputDuration
            while T > 0, abs(sourceTime(atOutputTime: T) - end) <= tol { T -= step }
            let tail = outputDuration - max(T, 0)
            if trimTail, tail > 0.2 {
                outputDuration = max(T, 0) + 0.15
                tailTrimmed = tail - 0.15; tailHold = 0.15
            } else { tailHold = tail }
        }
        // Start freeze: the same, from the front. Keep 0.1 s so the clip does not start cold.
        if trimTail, let first = built.first, first.play, outputDuration > 0.4 {
            let start = sourceTime(atOutputTime: 0), tol = 1 / sourceFPS, step = 1.0 / 120
            var T = 0.0
            while T < outputDuration - 0.1, abs(sourceTime(atOutputTime: T) - start) <= tol { T += step }
            if T > 0.2 { headOffset = T - 0.1; outputDuration -= headOffset; headTrimmed = headOffset }
        }
        outputFrameCount = max(1, Int((outputDuration * outputFPS).rounded(.down)))
    }

    func sourceTime(atOutputTime T: Double) -> Double {
        let t = unCut(min(max(T, 0), outputDuration) + headOffset) / stretch
        var lo = 0, hi = segs.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if segs[mid].outStart <= t { lo = mid } else { hi = mid - 1 }
        }
        let s = segs[lo]
        guard s.play else { return s.a * sourceDuration }
        let local = t - s.outStart
        if let e = s.ease {
            let x = s.dur > 0 ? min(local / s.dur, 1) : 1
            let u = (1 - arc) * e.eval(x) + arc * x
            return min(max(s.a + (s.b - s.a) * u, 0), 1) * sourceDuration
        }
        var l = 0, h = steps
        while h - l > 1 {
            let m = (l + h) / 2
            if s.cum[m] <= local { l = m } else { h = m }
        }
        let span = s.cum[l + 1] - s.cum[l]
        let f = span > 0 ? (local - s.cum[l]) / span : 0
        let frac = (Double(l) + f) / Double(steps)
        return (s.a + (s.b - s.a) * frac) * sourceDuration
    }

    func sample(_ i: Int) -> RemapSample {
        let tau = sourceTime(atOutputTime: Double(i) / outputFPS)
        return RemapSample(outputIndex: i, sourceTime: tau, sourcePos: tau * sourceFPS)
    }
}
