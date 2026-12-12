import SwiftUI

/// Cubic-bezier value graph, same convention as CSS and Node Video: x = time through the piece, y = progress through the source.
/// (x1, y1) and (x2, y2) are the two handles; the curve runs from (0, 0) to (1, 1).
struct Ease: Equatable {
    var x1: Double, y1: Double, x2: Double, y2: Double
    static let linear = Ease(x1: 0.17, y1: 0.17, x2: 0.83, y2: 0.83)

    /// y at time x (solves the bezier's x(t) = x by bisection).
    func eval(_ x: Double) -> Double {
        let xx = min(max(x, 0), 1)
        var lo = 0.0, hi = 1.0
        for _ in 0..<32 {
            let t = (lo + hi) / 2
            if bez(t, x1, x2) < xx { lo = t } else { hi = t }
        }
        return bez((lo + hi) / 2, y1, y2)
    }
    private func bez(_ t: Double, _ a: Double, _ b: Double) -> Double {
        let m = 1 - t
        return 3 * m * m * t * a + 3 * m * t * t * b + t * t * t
    }
}

/// One stretch of the edited clip, in output order. Positions are normalized source positions (0...1).
struct Piece: Identifiable, Equatable {
    enum Kind { case play, freeze }
    var id = UUID()
    var kind: Kind
    var from: Double          // play: start position. freeze: the held position.
    var to: Double            // play only. to < from means the piece plays in reverse.
    var seconds: Double = 0   // freeze: how long the frame is held. play with a curve: how long the piece lasts (0 = same as the source span).
    var ease: Ease? = nil     // play only: value graph for this piece. nil = the speed graph decides the speed.
    var reversed: Bool { kind == .play && to < from }
    var span: Double { abs(to - from) }
}

/// Split, reverse and freeze edits. The speed graph still shapes playback speed along the source position inside every play piece.
final class Timeline: ObservableObject {
    @Published var pieces: [Piece] = Timeline.initial()
    @Published var selectedID: UUID?
    static func initial() -> [Piece] { [Piece(kind: .play, from: 0, to: 1)] }

    var isTrivial: Bool { pieces.count == 1 && pieces[0].kind == .play && pieces[0].from == 0 && pieces[0].to == 1 && pieces[0].ease == nil }
    func reset() { pieces = Self.initial(); selectedID = nil }
    func copy() -> Timeline { let t = Timeline(); t.pieces = pieces; return t }

    func playIndex(at p: Double) -> Int? {
        pieces.firstIndex { $0.kind == .play && p >= min($0.from, $0.to) - 1e-9 && p <= max($0.from, $0.to) + 1e-9 }
    }

    func split(at p: Double) {
        guard let i = playIndex(at: p) else { return }
        let pc = pieces[i]
        guard abs(p - pc.from) > 0.01, abs(p - pc.to) > 0.01 else { return }
        var a = pc, b = pc
        a.id = UUID(); b.id = UUID()
        a.to = p; b.from = p
        a.ease = nil; b.ease = nil; a.seconds = 0; b.seconds = 0
        pieces.replaceSubrange(i...i, with: [a, b])
    }

    func reverse(at p: Double) {
        guard let i = playIndex(at: p) else { return }
        let pc = pieces[i]
        pieces[i].from = pc.to
        pieces[i].to = pc.from
    }

    /// Holds the frame at p for 1 s; tapping again at the same spot adds 0.5 s.
    func freeze(at p: Double) {
        if let i = pieces.firstIndex(where: { $0.kind == .freeze && abs($0.from - p) < 0.02 }) {
            pieces[i].seconds += 0.5
            return
        }
        guard let i = playIndex(at: p) else { return }
        let pc = pieces[i]
        var a = pc, b = pc
        a.id = UUID(); b.id = UUID()
        a.to = p; b.from = p
        a.ease = nil; b.ease = nil; a.seconds = 0; b.seconds = 0
        var parts: [Piece] = []
        if a.span > 0.005 { parts.append(a) }
        parts.append(Piece(kind: .freeze, from: p, to: p, seconds: 1))
        if b.span > 0.005 { parts.append(b) }
        pieces.replaceSubrange(i...i, with: parts)
    }

    /// Removes the freeze at p, or else the play piece under p (the last play piece is kept).
    func delete(at p: Double) {
        if let i = pieces.firstIndex(where: { $0.kind == .freeze && abs($0.from - p) < 0.02 }) {
            pieces.remove(at: i)
            return
        }
        guard pieces.filter({ $0.kind == .play }).count > 1, let i = playIndex(at: p) else { return }
        pieces.remove(at: i)
    }

    /// Quick output length for the UI (the exporter uses SpeedCurveMapper, which is finer).
    func outputDuration(curve: SpeedCurve, source: Double) -> Double {
        var t = 0.0
        for p in pieces {
            switch p.kind {
            case .freeze: t += p.seconds
            case .play:
                guard p.span > 0 else { continue }
                if p.ease != nil { t += p.seconds > 0 ? p.seconds : source * p.span; continue }
                let n = 200
                for k in 0..<n {
                    let u = p.from + (p.to - p.from) * (Double(k) + 0.5) / Double(n)
                    t += source * p.span / Double(n) / curve.speed(at: u)
                }
            }
        }
        return t
    }

    struct Chip: Identifiable { let id: UUID; let text: String }
    var chips: [Chip] {
        zip(pieces, summaryChips).map { Chip(id: $0.id, text: $1) }
    }

    private var selectedIndex: Int? {
        guard let s = selectedID else { return nil }
        return pieces.firstIndex { $0.id == s }
    }

    /// Selection first, playhead second: these are what the editor buttons call.
    func splitAction(at p: Double) { split(at: p); selectedID = nil }

    func reverseSelected(orAt p: Double) {
        if let i = selectedIndex, pieces[i].kind == .play {
            let a = pieces[i].from
            pieces[i].from = pieces[i].to
            pieces[i].to = a
            return
        }
        reverse(at: p)
    }

    func freezeAction(at p: Double) {
        if let i = selectedIndex, pieces[i].kind == .freeze { pieces[i].seconds += 0.5; return }
        freeze(at: p)
        selectedID = pieces.first(where: { $0.kind == .freeze && abs($0.from - p) < 0.02 })?.id
    }

    func deleteSelected(orAt p: Double) {
        if let i = selectedIndex {
            if pieces[i].kind == .play && pieces.filter({ $0.kind == .play }).count <= 1 { return }
            pieces.remove(at: i)
            selectedID = nil
            return
        }
        delete(at: p)
    }

    func adjustFreeze(by d: Double) {
        guard let i = selectedIndex, pieces[i].kind == .freeze else { return }
        pieces[i].seconds = max(0.1, pieces[i].seconds + d)
    }

    var selectedPiece: Piece? { selectedIndex.map { pieces[$0] } }

    /// The play piece the curve editor works on: the selected one, otherwise the one under the playhead.
    func targetIndex(at p: Double) -> Int? {
        if let i = selectedIndex, pieces[i].kind == .play { return i }
        return playIndex(at: p)
    }

    /// Sets (or clears, with nil) the curve of a piece. A new curve keeps the piece's current length.
    func setEase(at i: Int, _ e: Ease?, defaultSeconds: Double) {
        guard pieces.indices.contains(i), pieces[i].kind == .play else { return }
        pieces[i].ease = e
        if e != nil, pieces[i].seconds <= 0 { pieces[i].seconds = max(0.1, defaultSeconds) }
        if e == nil { pieces[i].seconds = 0 }
    }

    func setSeconds(at i: Int, _ v: Double) {
        guard pieces.indices.contains(i), pieces[i].kind == .play, pieces[i].ease != nil else { return }
        pieces[i].seconds = max(0.1, v)
    }

    var summaryChips: [String] {
        pieces.map { p in
            switch p.kind {
            case .freeze: return String(format: "❄ %.1fs", p.seconds)
            case .play:   return String(format: "%@ %d–%d%%", p.reversed ? "◀" : "▶", Int((min(p.from, p.to) * 100).rounded()), Int((max(p.from, p.to) * 100).rounded()))
            }
        }
    }
}
