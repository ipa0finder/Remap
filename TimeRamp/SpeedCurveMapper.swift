import Foundation

struct RemapSample {
    let outputIndex: Int
    let sourceTime: Double   // seconds into the source clip
    let sourcePos: Double    // fractional source frame index (sourceTime * sourceFPS)
}

/// Turns the speed graph into exact source timestamps for every output frame.
/// Graph semantics: x = position in the source clip, y = playback speed there.
/// Output time is the integral of 1/speed over the source, inverted by table lookup,
/// so time can never run backwards or drift when the speed ramps.
final class SpeedCurveMapper {
    let sourceDuration: Double, sourceFPS: Double, outputFPS: Double
    let outputDuration: Double
    let outputFrameCount: Int
    private let cum: [Double]
    private let n = 4096

    /// Call on the main thread: the curve is snapshotted here, so the mapper is safe to use on worker queues.
    init(curve: SpeedCurve, sourceDuration: Double, sourceFPS: Double, outputFPS: Double) {
        self.sourceDuration = sourceDuration
        self.sourceFPS = sourceFPS
        self.outputFPS = outputFPS
        let steps = 4096
        let dt = sourceDuration / Double(steps)
        var c = [0.0]
        c.reserveCapacity(steps + 1)
        for k in 0..<steps {
            let u = (Double(k) + 0.5) / Double(steps)
            c.append(c[k] + dt / curve.speed(at: u))
        }
        cum = c
        outputDuration = c[steps]
        outputFrameCount = max(1, Int((c[steps] * outputFPS).rounded(.down)))
    }

    func sourceTime(atOutputTime T: Double) -> Double {
        let t = min(max(T, 0), outputDuration)
        var lo = 0, hi = n
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if cum[mid] <= t { lo = mid } else { hi = mid }
        }
        let span = cum[lo + 1] - cum[lo]
        let f = span > 0 ? (t - cum[lo]) / span : 0
        return (Double(lo) + f) / Double(n) * sourceDuration
    }

    func sample(_ i: Int) -> RemapSample {
        let tau = sourceTime(atOutputTime: Double(i) / outputFPS)
        return RemapSample(outputIndex: i, sourceTime: tau, sourcePos: tau * sourceFPS)
    }
}
