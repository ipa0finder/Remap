import SwiftUI

struct Handle: Equatable, Codable { var dt: Double; var dv: Double }

/// t = normalized source time 0...1, v = log10(speed) in -1...1  (0.1x ... 10x)
struct Keyframe: Identifiable, Equatable, Codable {
    var id = UUID()
    var t: Double
    var v: Double
    var inH = Handle(dt: -0.06, dv: 0)
    var outH = Handle(dt: 0.06, dv: 0)
    var broken = false      // false: handles stay collinear (continuous speed through the key, like AE). true: each handle moves alone.
}

final class SpeedCurve: ObservableObject {
    /// The one speed graph the whole app edits, previews and exports.
    static let shared = SpeedCurve()

    @Published var keys: [Keyframe] = SpeedCurve.flat()
    /// 0...1: blends every Bezier ramp toward steady motion so it keeps travelling instead of creeping into a dead tail.
    @Published var arcBlend = 0.0
    /// Lock duration: while on, edits redistribute the other keys' speeds so the clip's output length stays what it was.
    @Published var lockDuration = false { didSet { lockTarget = nil } }
    private var lockTarget: Double?
    static func flat() -> [Keyframe] { [Keyframe(t: 0, v: 0), Keyframe(t: 1, v: 0)] }
    func reset() { keys = Self.flat(); lockTarget = nil }

    static func bez(_ p0: Double, _ p1: Double, _ p2: Double, _ p3: Double, _ u: Double) -> Double {
        let m = 1 - u
        return m*m*m*p0 + 3*m*m*u*p1 + 3*m*u*u*p2 + u*u*u*p3
    }

    func value(at tIn: Double) -> Double {
        let t = min(max(tIn, 0), 1)
        guard keys.count >= 2 else { return 0 }
        var i = 0
        while i < keys.count - 2 && t > keys[i + 1].t { i += 1 }
        let a = keys[i], b = keys[i + 1]
        let w = max(b.t - a.t, 1e-6)
        let x1 = a.t + min(max(a.outH.dt, 0), w / 2)
        let x2 = b.t + max(min(b.inH.dt, 0), -w / 2)
        let y1 = a.v + a.outH.dv, y2 = b.v + b.inH.dv
        var lo = 0.0, hi = 1.0
        for _ in 0..<24 {
            let u = (lo + hi) / 2
            if Self.bez(a.t, x1, x2, b.t, u) < t { lo = u } else { hi = u }
        }
        return min(max(Self.bez(a.v, y1, y2, b.v, (lo + hi) / 2), -1), 1)
    }

    func speed(at t: Double) -> Double { pow(10, value(at: t)) }

    /// Output duration = integral of dt / speed.
    func outputDuration(source: Double) -> Double {
        let n = 600
        var sum = 0.0
        for i in 0..<n { sum += (source / Double(n)) / speed(at: (Double(i) + 0.5) / Double(n)) }
        return sum
    }

    func move(_ id: UUID, t: Double, v: Double) {
        guard let i = keys.firstIndex(where: { $0.id == id }) else { return }
        if lockDuration && lockTarget == nil { lockTarget = outputDuration(source: 1) }
        keys[i].v = min(max(v, -1), 1)
        if i > 0 && i < keys.count - 1 {
            keys[i].t = min(max(t, keys[i - 1].t + 0.01), keys[i + 1].t - 0.01)
        }
        compensate(except: id)
    }

    func setHandle(_ id: UUID, out: Bool, dt: Double, dv: Double) {
        guard let i = keys.firstIndex(where: { $0.id == id }) else { return }
        if lockDuration && lockTarget == nil { lockTarget = outputDuration(source: 1) }
        if out, i < keys.count - 1 {
            let w = keys[i + 1].t - keys[i].t
            keys[i].outH = Handle(dt: min(max(dt, 0), w / 2), dv: dv)
        } else if !out, i > 0 {
            let w = keys[i].t - keys[i - 1].t
            keys[i].inH = Handle(dt: max(min(dt, 0), -w / 2), dv: dv)
        }
        if !keys[i].broken { align(i, followOut: out) }
        compensate(except: id)
    }

    /// Continuous key: the other handle takes the dragged handle's slope and keeps its own influence (length).
    private func align(_ i: Int, followOut: Bool) {
        guard i > 0, i < keys.count - 1 else { return }
        let src = followOut ? keys[i].outH : keys[i].inH
        guard abs(src.dt) > 1e-4 else { return }
        let slope = src.dv / src.dt
        if followOut { keys[i].inH.dv = slope * keys[i].inH.dt } else { keys[i].outH.dv = slope * keys[i].outH.dt }
    }

    func toggleBreak(_ id: UUID) {
        guard let i = keys.firstIndex(where: { $0.id == id }) else { return }
        keys[i].broken.toggle()
        if !keys[i].broken { align(i, followOut: true) }
    }

    /// Easy Ease: flat slope with 33% influence into and out of the key.
    func easyEase(_ id: UUID) {
        guard let i = keys.firstIndex(where: { $0.id == id }) else { return }
        if lockDuration && lockTarget == nil { lockTarget = outputDuration(source: 1) }
        if i < keys.count - 1 { keys[i].outH = Handle(dt: 0.33 * (keys[i + 1].t - keys[i].t), dv: 0) }
        if i > 0 { keys[i].inH = Handle(dt: -0.33 * (keys[i].t - keys[i - 1].t), dv: 0) }
        compensate(except: id)
    }

    /// Bisection on a log-speed offset for every other key so the output length returns to the locked value.
    private func compensate(except id: UUID) {
        guard lockDuration, let target = lockTarget else { return }
        let base = keys
        func apply(_ d: Double) { for i in keys.indices where keys[i].id != id { keys[i].v = min(max(base[i].v + d, -1), 1) } }
        var lo = -1.0, hi = 1.0
        for _ in 0..<16 {
            let m = (lo + hi) / 2
            apply(m)
            if outputDuration(source: 1) > target { lo = m } else { hi = m }
        }
        apply((lo + hi) / 2)
    }

    @discardableResult
    func add(at t: Double) -> UUID? {
        if let near = keys.first(where: { abs($0.t - t) < 0.02 }) { return near.id }
        guard let idx = keys.firstIndex(where: { $0.t > t }), idx > 0 else { return nil }
        let eps = 0.005
        let slope = (value(at: t + eps) - value(at: t - eps)) / (2 * eps)
        let d = 0.05
        let k = Keyframe(t: t, v: value(at: t), inH: Handle(dt: -d, dv: -d * slope), outH: Handle(dt: d, dv: d * slope))
        keys.insert(k, at: idx)
        return k.id
    }

    func remove(_ id: UUID) {
        guard let i = keys.firstIndex(where: { $0.id == id }), i > 0, i < keys.count - 1 else { return }
        keys.remove(at: i)
        lockTarget = nil
    }

    /// points are (t, log10 speed); flat tangents.
    func preset(_ pts: [(Double, Double)]) {
        lockTarget = nil
        keys = pts.map { Keyframe(t: $0.0, v: $0.1, inH: Handle(dt: -0.08, dv: 0), outH: Handle(dt: 0.08, dv: 0)) }
    }
}
