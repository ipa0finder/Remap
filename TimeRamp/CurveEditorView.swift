import SwiftUI

private func E(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Ease { Ease(x1: a, y1: b, x2: c, y2: d) }

/// Value-graph presets. The first group are the time-remap graphs from the Node Video / TikTok tutorial (fast start, soft landing);
/// they were read off the video's on-screen labels, so treat the last digit as approximate.
let curvePresets: [Ease] = [
    E(0.17, 0.17, 0.83, 0.83),
    E(0.28, 1.00, 0.00, 0.91), E(0.26, 0.96, 0.00, 0.87), E(0.27, 0.83, 0.33, 0.73), E(0.18, 0.68, 0.00, 0.76),
    E(0.21, 0.81, 0.00, 0.91), E(0.40, 0.82, 0.00, 0.89), E(0.07, 0.98, 0.00, 0.86), E(0.32, 0.65, 0.19, 0.93),
    E(0.32, 0.69, 0.00, 0.93), E(0.25, 0.43, 0.00, 0.92), E(0.23, 0.41, 0.00, 0.93), E(0.62, 0.88, 0.12, 0.98),
    E(0.34, 0.28, 0.66, 0.85), E(0.48, 0.06, 0.00, 0.90),
    E(0.42, 0.00, 0.58, 1.00), E(0.42, 0.00, 1.00, 1.00), E(0.00, 0.00, 0.58, 1.00),
]

/// Node Video style time-remap editor: preset graphs down the side, a value graph with two draggable handles,
/// the numeric GRAPH VALUE, and how long the piece lasts. It edits the selected piece (or the one under the playhead).
struct CurveEditorView: View {
    @EnvironmentObject var timeline: Timeline
    @EnvironmentObject var player: PlayerModel
    var onInteract: (Bool) -> Void = { _ in }

    private let pad: CGFloat = 16
    private var index: Int? { timeline.targetIndex(at: player.progress) }
    private var piece: Piece? { index.map { timeline.pieces[$0] } }
    private var sourceSeconds: Double { max(player.duration, 0.1) * (piece?.span ?? 1) }
    private var ease: Ease { piece?.ease ?? .linear }

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { geo in
                let side = min(geo.size.width - 66, 290)
                HStack(alignment: .top, spacing: 10) {
                    presetColumn(side)
                    graph(side)
                }
            }
            .frame(height: 292)

            Text("GRAPH VALUE  " + String(format: "%.2f, %.2f, %.2f, %.2f", ease.x1, ease.y1, ease.x2, ease.y2))
                .font(.system(size: 14, weight: .bold, design: .monospaced)).foregroundColor(Theme.cyan)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let i = index, let p = piece, p.ease != nil {
                HStack(spacing: 10) {
                    Text("Duration").font(.system(size: 13, weight: .semibold, design: .rounded)).opacity(0.6)
                    Slider(value: Binding(get: { p.seconds }, set: { timeline.setSeconds(at: i, $0) }),
                           in: 0.3...max(sourceSeconds * 4, 8)).tint(Theme.cyan)
                    Text(String(format: "%.1fs", p.seconds)).font(.system(size: 13, weight: .semibold, design: .monospaced)).frame(width: 46, alignment: .trailing)
                }
                HStack(spacing: 8) {
                    pill("Linear") { timeline.setEase(at: i, .linear, defaultSeconds: sourceSeconds) }
                    pill("Use speed graph") { timeline.setEase(at: i, nil, defaultSeconds: 0) }
                }
            } else {
                Text("Pick a graph on the left, or drag the two handles, to remap time with a curve. Until then the Speed graph decides the speed.")
                    .font(.system(size: 12)).foregroundColor(.white.opacity(0.45)).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func pill(_ title: String, action: @escaping () -> Void) -> some View {
        Button { Haptic.tap(); action() } label: {
            Text(title).font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundColor(.white)
                .frame(maxWidth: .infinity).padding(.vertical, 9).background(Color.white.opacity(0.09), in: Capsule())
        }.buttonStyle(PressStyle())
    }

    private func presetColumn(_ side: CGFloat) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 8) {
                ForEach(curvePresets.indices, id: \.self) { i in
                    let e = curvePresets[i]
                    let on = piece?.ease == e
                    Button {
                        Haptic.tick()
                        if let idx = index { timeline.setEase(at: idx, e, defaultSeconds: sourceSeconds) }
                    } label: {
                        Canvas { ctx, size in
                            var path = Path()
                            for k in 0...40 {
                                let x = Double(k) / 40
                                let pt = CGPoint(x: 6 + x * (size.width - 12), y: size.height - 6 - e.eval(x) * (size.height - 12))
                                k == 0 ? path.move(to: pt) : path.addLine(to: pt)
                            }
                            ctx.stroke(path, with: .color(on ? .white : Theme.cyan), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        }
                        .frame(width: 52, height: 52)
                        .background(on ? AnyShapeStyle(Theme.grad.opacity(0.45)) : AnyShapeStyle(Color.white.opacity(0.07)), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }.buttonStyle(PressStyle())
                }
            }
        }
        .frame(width: 56, height: side)
    }

    private func graph(_ side: CGFloat) -> some View {
        let pw = side - 2 * pad, ph = side - 2 * pad
        func X(_ x: Double) -> CGFloat { pad + CGFloat(x) * pw }
        func Y(_ y: Double) -> CGFloat { pad + CGFloat(1 - y) * ph }
        let e = ease
        return ZStack(alignment: .topLeading) {
            Canvas { ctx, size in
                for k in 0...4 {
                    let f = Double(k) / 4
                    var v = Path(); v.move(to: CGPoint(x: X(f), y: Y(0))); v.addLine(to: CGPoint(x: X(f), y: Y(1)))
                    var h = Path(); h.move(to: CGPoint(x: X(0), y: Y(f))); h.addLine(to: CGPoint(x: X(1), y: Y(f)))
                    ctx.stroke(v, with: .color(.white.opacity(0.08)), lineWidth: 1)
                    ctx.stroke(h, with: .color(.white.opacity(0.08)), lineWidth: 1)
                }
                var diag = Path(); diag.move(to: CGPoint(x: X(0), y: Y(0))); diag.addLine(to: CGPoint(x: X(1), y: Y(1)))
                ctx.stroke(diag, with: .color(.white.opacity(0.12)), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                var h1 = Path(); h1.move(to: CGPoint(x: X(0), y: Y(0))); h1.addLine(to: CGPoint(x: X(e.x1), y: Y(e.y1)))
                var h2 = Path(); h2.move(to: CGPoint(x: X(1), y: Y(1))); h2.addLine(to: CGPoint(x: X(e.x2), y: Y(e.y2)))
                ctx.stroke(h1, with: .color(.orange), lineWidth: 2)
                ctx.stroke(h2, with: .color(.orange), lineWidth: 2)
                var curve = Path()
                for k in 0...120 {
                    let x = Double(k) / 120
                    let pt = CGPoint(x: X(x), y: Y(e.eval(x)))
                    k == 0 ? curve.move(to: pt) : curve.addLine(to: pt)
                }
                ctx.stroke(curve, with: .color(Theme.cyan.opacity(0.3)), style: StrokeStyle(lineWidth: 9, lineCap: .round))
                ctx.stroke(curve, with: .color(.white), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                // playhead: where the current source position sits on this piece's curve
                if let p = piece, p.span > 0 {
                    let u = min(max((player.progress - p.from) / (p.to - p.from), 0), 1)
                    var best = 0.0, err = Double.infinity
                    for k in 0...100 { let x = Double(k) / 100; let d = abs(e.eval(x) - u); if d < err { err = d; best = x } }
                    ctx.fill(Path(ellipseIn: CGRect(x: X(best) - 5, y: Y(u) - 5, width: 10, height: 10)), with: .color(.orange))
                }
            }
            .frame(width: side, height: side)
            .background(Color(white: 0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            handle(1, e, side, X(e.x1), Y(e.y1), pw, ph)
            handle(2, e, side, X(e.x2), Y(e.y2), pw, ph)
        }
        .frame(width: side, height: side)
        .coordinateSpace(name: "curve")
    }

    private func handle(_ which: Int, _ e: Ease, _ side: CGFloat, _ px: CGFloat, _ py: CGFloat, _ pw: CGFloat, _ ph: CGFloat) -> some View {
        Circle().fill(Color.blue).overlay(Circle().stroke(Color.white, lineWidth: 2))
            .frame(width: 18, height: 18)
            .padding(14).contentShape(Circle())
            .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("curve"))
                .onChanged { g in
                    onInteract(true)
                    guard let idx = index else { return }
                    let x = min(max(Double((g.location.x - pad) / pw), 0), 1)
                    let y = min(max(Double(1 - (g.location.y - pad) / ph), 0), 1)
                    var n = piece?.ease ?? .linear
                    if which == 1 { n.x1 = x; n.y1 = y } else { n.x2 = x; n.y2 = y }
                    timeline.setEase(at: idx, n, defaultSeconds: sourceSeconds)
                }
                .onEnded { _ in onInteract(false) })
            .position(x: px, y: py)
    }
}
