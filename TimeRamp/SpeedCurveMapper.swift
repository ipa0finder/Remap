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
    let outputDuration: Double
    let outputFrameCount: Int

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
    init(curve: SpeedCurve, timeline: Timeline, sourceDuration: Double, sourceFPS: Double, outputFPS: Double, speedScale: Double = 1) {
        stretch = 1 / max(speedScale, 0.01)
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
        outputFrameCount = max(1, Int((t * stretch * outputFPS).rounded(.down)))
    }

    func sourceTime(atOutputTime T: Double) -> Double {
        let t = min(max(T, 0), outputDuration) / stretch
        var lo = 0, hi = segs.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if segs[mid].outStart <= t { lo = mid } else { hi = mid - 1 }
        }
        let s = segs[lo]
        guard s.play else { return s.a * sourceDuration }
        let local = t - s.outStart
        if let e = s.ease {
            let u = e.eval(s.dur > 0 ? local / s.dur : 1)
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
