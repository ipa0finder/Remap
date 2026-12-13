import SwiftUI

private func E(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Ease { Ease(x1: a, y1: b, x2: c, y2: d) }

/// The side list on the Curve Editor: Node Video's first eight graphs (handles read off its screenshot / icons).
/// x = time through the piece, y = progress through the source.
let curvePresets: [Ease] = [
    Ease.linear,                                    // 1 linear
    E(0.50, 0.00, 0.50, 1.00),                      // 2 ease in-out (handles read off the Node Video screenshot)
    E(0.00, 0.00, 0.58, 1.00),                      // 3 ease out
    E(0.16, 1.00, 0.30, 1.00),                      // 4 strong ease out
    E(0.42, 0.00, 1.00, 1.00),                      // 5 ease in
    E(0.36, 0.00, 0.66, -0.56),                     // 6 anticipation: backs up first, then goes
    Ease(x1: 0, y1: 0, x2: 1, y2: 1, wave: 1),      // 7 bounce
    Ease(x1: 0, y1: 0, x2: 1, y2: 1, wave: 2),      // 8 elastic
]

/// The 22 "Time Remap Graphs" from the video, in the order they appear, with the GRAPH VALUE (x1, y1, x2, y2) shown on screen.
let premadeGraphs: [Ease] = [
    E(0.00, 0.00, 1.00, 1.00), E(0.27, 0.83, 0.33, 0.73), E(0.18, 0.68, 0.00, 0.76), E(0.28, 1.00, 0.00, 0.91),
    E(0.23, 0.41, 0.00, 0.93), E(0.26, 0.96, 0.00, 0.87), E(0.24, 0.70, 0.00, 0.84), E(0.17, 0.17, 0.83, 0.83),
    E(0.21, 0.81, 0.00, 0.91), E(0.34, 0.28, 0.00, 0.85), E(0.48, 0.06, 0.00, 0.90), E(0.40, 0.82, 0.00, 0.89),
    E(0.07, 0.98, 0.00, 0.86), E(0.25, 0.43, 0.00, 0.92), E(0.32, 0.69, 0.00, 0.93), E(0.32, 0.65, 0.19, 0.93),
    E(0.62, 0.88, 0.12, 0.98), E(0.27, 0.99, 0.00, 0.96), E(0.10, 0.96, 0.00, 0.98), E(0.16, 0.94, 0.84, 0.02),
    E(0.06, 0.45, 0.00, 0.95), E(0.33, 0.00, 0.67, 1.00),
]

private enum NV {
    static let orange = Color(red: 1.0, green: 0.62, blue: 0.10)     // playhead, same family as the speed graph's
    static let well = Color.white.opacity(0.07)
    static let track = Color(white: 0.05)
}

private func timecode(_ seconds: Double) -> String {
    let s = max(seconds, 0)
    let whole = Int(s)
    let frames = Int((s - Double(whole)) * 30)
    return String(format: "%d:%02d:%02d:%02d", whole / 3600, (whole / 60) % 60, whole % 60, frames)
}

/// Where the graph box sits inside the graph panel (value 0 at the bottom edge of the box, value 1 at the top edge).
private struct BoxGeo {
    let x0: CGFloat, w: CGFloat, y0: CGFloat, h: CGFloat
    func X(_ x: Double) -> CGFloat { x0 + CGFloat(x) * w }
    func Y(_ y: Double) -> CGFloat { y0 - CGFloat(y) * h }
    func xValue(_ px: CGFloat) -> Double { Double((px - x0) / w) }
    func yValue(_ py: CGFloat) -> Double { Double((y0 - py) / h) }
}

private struct PresetIcon: View {
    let ease: Ease
    let on: Bool
    var body: some View {
        Canvas { ctx, size in
            var lo = 0.0, hi = 1.0
            for k in 0...40 { let v = ease.eval(Double(k) / 40); lo = min(lo, v); hi = max(hi, v) }
            let pad: CGFloat = 8
            var path = Path()
            for k in 0...40 {
                let x = Double(k) / 40
                let y = (ease.eval(x) - lo) / (hi - lo)
                let pt = CGPoint(x: pad + CGFloat(x) * (size.width - 2 * pad), y: size.height - pad - CGFloat(y) * (size.height - 2 * pad))
                if k == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
            let ink: Color = on ? Theme.cyan : Color.white.opacity(0.85)
            ctx.stroke(path, with: .color(ink), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
        }
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(on ? Color.white.opacity(0.1) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(on ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.clear), lineWidth: 2))
    }
}

/// One graph drawn as a small card: box, yellow-less handle lines, the curve, and the GRAPH VALUE underneath.
private struct GraphCard: View {
    let ease: Ease
    let number: Int
    let on: Bool
    var body: some View {
        VStack(spacing: 8) {
            Canvas { ctx, size in
                let pad: CGFloat = 10
                let box = CGRect(x: pad, y: pad, width: size.width - 2 * pad, height: size.height - 2 * pad)
                ctx.fill(Path(roundedRect: box, cornerRadius: 10), with: .color(Color.black.opacity(0.45)))
                ctx.stroke(Path(roundedRect: box, cornerRadius: 10), with: .color(Color.white.opacity(0.14)), lineWidth: 1)
                func pt(_ x: Double, _ y: Double) -> CGPoint {
                    CGPoint(x: box.minX + CGFloat(x) * box.width, y: box.maxY - CGFloat(y) * box.height)
                }
                var h1 = Path(); h1.move(to: pt(0, 0)); h1.addLine(to: pt(ease.x1, ease.y1))
                var h2 = Path(); h2.move(to: pt(1, 1)); h2.addLine(to: pt(ease.x2, ease.y2))
                ctx.stroke(h1, with: .color(Theme.cyan.opacity(0.55)), lineWidth: 1.5)
                ctx.stroke(h2, with: .color(Theme.cyan.opacity(0.55)), lineWidth: 1.5)
                var curve = Path()
                for k in 0...80 {
                    let x = Double(k) / 80
                    let p = pt(x, ease.eval(x))
                    if k == 0 { curve.move(to: p) } else { curve.addLine(to: p) }
                }
                let shade = GraphicsContext.Shading.linearGradient(
                    Gradient(colors: [Theme.cyan, Theme.blue]), startPoint: pt(0, 0), endPoint: pt(1, 1))
                ctx.stroke(curve, with: shade, style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
                for hp in [pt(ease.x1, ease.y1), pt(ease.x2, ease.y2)] {
                    ctx.fill(Path(ellipseIn: CGRect(x: hp.x - 4, y: hp.y - 4, width: 8, height: 8)), with: .color(Color.white))
                }
            }
            .frame(height: 112)
            VStack(spacing: 2) {
                Text("Graph \(number)").font(.system(size: 13, weight: .bold, design: .rounded)).foregroundColor(.white)
                Text(String(format: "%.2f, %.2f, %.2f, %.2f", ease.x1, ease.y1, ease.x2, ease.y2))
                    .font(.system(size: 11, weight: .medium, design: .rounded)).monospacedDigit().foregroundColor(Color.white.opacity(0.55))
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(Color.white.opacity(on ? 0.12 : 0.06), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .stroke(on ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.clear), lineWidth: 2))
    }
}

/// Full page of every premade graph. Tapping one hands it back to the Curve Editor straight away.
struct PremadeGraphsView: View {
    let current: Ease?
    let onPick: (Ease) -> Void
    let onBack: () -> Void
    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                bar
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 14) {
                        Text("Tap a graph to put it on the Curve Editor.")
                            .font(.system(size: 13, weight: .medium, design: .rounded)).foregroundColor(Color.white.opacity(0.55))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(premadeGraphs.indices, id: \.self) { i in
                                cell(i)
                            }
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 14)
                }
            }
        }
    }

    private var bar: some View {
        HStack(spacing: 10) {
            Button { Haptic.tap(); onBack() } label: {
                Image(systemName: "arrow.left").font(.system(size: 16, weight: .bold)).foregroundColor(.white)
                    .frame(width: 38, height: 38).background(Color.black.opacity(0.2), in: Circle())
            }.buttonStyle(PressStyle())
            Text("Premade Graphs").font(.system(size: 20, weight: .bold, design: .rounded)).foregroundColor(.white)
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(Theme.grad.ignoresSafeArea(edges: .top))
    }

    private func cell(_ i: Int) -> some View {
        let e = premadeGraphs[i]
        return Button {
            Haptic.tick()
            onPick(e)
        } label: {
            GraphCard(ease: e, number: i + 1, on: current == e)
        }.buttonStyle(PressStyle())
    }
}

/// Node Video's Curve Editor layout in this app's own look: title bar with back and undo/redo, Time Remap row, KeyFrames row,
/// preset graphs down the left, the value graph with two draggable handles (corner values labelled), and the clip timeline strip.
struct CurveEditorView: View {
    @EnvironmentObject var timeline: Timeline
    @EnvironmentObject var player: PlayerModel
    var onInteract: (Bool) -> Void = { _ in }
    var onBack: () -> Void = {}

    private let yLo = -0.7
    private let yHi = 1.7
    private let panelH: CGFloat = 230
    private let colW: CGFloat = 46
    @State private var dragging = false
    @State private var showPremade = false

    private var index: Int? { timeline.targetIndex(at: player.progress) }
    private var piece: Piece? { index.map { timeline.pieces[$0] } }
    private var sourceSeconds: Double { max(player.duration, 0.1) * (piece?.span ?? 1) }
    private var ease: Ease { piece?.ease ?? Ease.linear }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            VStack(spacing: 8) {
                remapRow
                keyframeRow
                graphArea
                durationRow
                timelineStrip
            }.padding(10)
        }
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .fullScreenCover(isPresented: $showPremade) {
            PremadeGraphsView(current: piece?.ease, onPick: { applyPremade($0) }, onBack: { showPremade = false })
        }
    }

    private func applyPremade(_ e: Ease) {
        showPremade = false
        guard let i = index else { return }
        Haptic.tap()
        if piece?.ease != e { timeline.checkpoint() }
        timeline.setEase(at: i, e, defaultSeconds: sourceSeconds)
    }

    // MARK: title bar

    private func circleButton(_ name: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                .frame(width: 34, height: 34).background(Color.black.opacity(0.2), in: Circle())
        }
        .buttonStyle(PressStyle()).opacity(enabled ? 1 : 0.4).disabled(!enabled)
    }

    private var titleBar: some View {
        HStack(spacing: 10) {
            circleButton("arrow.left") { Haptic.tap(); onBack() }
            Text("Curve Editor").font(.system(size: 18, weight: .bold, design: .rounded)).foregroundColor(.white)
            Spacer()
            circleButton("arrow.uturn.backward", enabled: timeline.undoCount > 0) { Haptic.tap(); timeline.undo() }
            circleButton("arrow.uturn.forward", enabled: timeline.redoCount > 0) { Haptic.tap(); timeline.redo() }
        }
        .padding(.horizontal, 10).frame(height: 48).frame(maxWidth: .infinity).background(Theme.grad)
    }

    // MARK: Time Remap row (+ timer button) and KeyFrames row (+ add button)

    private func toggleCurve() {
        guard let i = index, let p = piece else { Haptic.tick(); return }
        Haptic.tap()
        timeline.checkpoint()
        if p.ease != nil { timeline.setEase(at: i, nil, defaultSeconds: 0) }
        else { timeline.setEase(at: i, Ease.linear, defaultSeconds: sourceSeconds) }
    }

    private func squareButton(_ name: String, on: Bool = true, action: @escaping () -> Void) -> some View {
        let fill: AnyShapeStyle = on ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.12))
        return Button(action: action) {
            Image(systemName: name).font(.system(size: 19, weight: .semibold)).foregroundColor(.white)
                .frame(width: 40, height: 40)
                .background(fill, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        }.buttonStyle(PressStyle())
    }

    private var remapRow: some View {
        HStack(spacing: 8) {
            squareButton("timer", on: piece?.ease != nil) { toggleCurve() }
            HStack(spacing: 10) {
                Image(systemName: "chart.xyaxis.line").font(.system(size: 16, weight: .semibold)).foregroundColor(Color.white.opacity(0.7))
                Text("Time Remap").font(.system(size: 16, weight: .semibold, design: .rounded)).foregroundColor(.white)
                Spacer()
                Text(timecode(player.progress * player.duration))
                    .font(.system(size: 16, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(Theme.grad)
            }
            .padding(.horizontal, 14).frame(height: 40).frame(maxWidth: .infinity)
            .background(NV.well, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
    }

    private var keyPositions: [Double] {
        var xs: [Double] = []
        for p in timeline.pieces { xs.append(p.from); xs.append(p.kind == .play ? p.to : p.from) }
        var uniq: [Double] = []
        for x in xs.sorted() where !uniq.contains(where: { abs($0 - x) < 0.004 }) { uniq.append(x) }
        return uniq
    }

    private func diamond(active: Bool) -> some View {
        let fill: AnyShapeStyle = active ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.clear)
        return RoundedRectangle(cornerRadius: 2, style: .continuous).fill(fill)
            .overlay(RoundedRectangle(cornerRadius: 2, style: .continuous).stroke(Color.white.opacity(active ? 0 : 0.5), lineWidth: 1.5))
            .frame(width: 13, height: 13).rotationEffect(.degrees(45))
    }

    private var keyframeRow: some View {
        HStack(spacing: 8) {
            squareButton("plus") { Haptic.tap(); timeline.splitAction(at: player.progress) }
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .topLeading) {
                    NV.track
                    Path { p in
                        p.move(to: CGPoint(x: 10, y: 20))
                        p.addLine(to: CGPoint(x: w - 10, y: 20))
                    }.stroke(Color.white.opacity(0.5), style: StrokeStyle(lineWidth: 1.5, dash: [7, 6]))
                    Text("KeyFrames").font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundColor(Color.white.opacity(0.8))
                        .padding(.horizontal, 6).background(NV.track).position(x: w / 2, y: 20)
                    ForEach(keyPositions.indices, id: \.self) { k in
                        let kp = keyPositions[k]
                        let act = piece.map { abs($0.from - kp) < 0.004 || abs($0.to - kp) < 0.004 } ?? false
                        diamond(active: act).position(x: 14 + CGFloat(kp) * (w - 28), y: 20)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            }.frame(height: 40)
        }
    }

    // MARK: preset graphs + value graph

    private var graphArea: some View {
        HStack(alignment: .top, spacing: 0) {
            presetColumn
            graphPanel
        }
        .frame(height: panelH)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var presetColumn: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 6) {
                ForEach(curvePresets.indices, id: \.self) { i in
                    presetButton(i)
                }
            }.padding(.vertical, 8)
        }
        .frame(width: colW, height: panelH)
    }

    private func presetButton(_ i: Int) -> some View {
        let e = curvePresets[i]
        let on = piece?.ease == e
        return Button {
            Haptic.tick()
            guard let idx = index else { return }
            if piece?.ease != e { timeline.checkpoint() }
            timeline.setEase(at: idx, e, defaultSeconds: sourceSeconds)
        } label: {
            PresetIcon(ease: e, on: on).frame(width: 36, height: 36)
        }.buttonStyle(PressStyle())
    }

    private var graphPanel: some View {
        GeometryReader { geo in
            let bw = max(geo.size.width - 40 - 30, 60)
            let bh = min(bw * 0.42, 100)
            let g = BoxGeo(x0: 40, w: bw, y0: geo.size.height / 2 + bh / 2, h: bh)
            panelBody(g, geo.size)
        }
        .frame(height: panelH)
    }

    private func panelBody(_ g: BoxGeo, _ size: CGSize) -> some View {
        let e = ease
        return ZStack(alignment: .topLeading) {
            Canvas { ctx, _ in
                let box = CGRect(x: g.x0, y: g.Y(1), width: g.w, height: g.h)
                let boxPath = Path(roundedRect: box, cornerRadius: 12)
                var inner = ctx
                inner.clip(to: boxPath)
                inner.fill(Path(box), with: .color(Color.black.opacity(0.45)))
                let cols = 24, rows = 10
                for k in 1..<cols {
                    var v = Path(); let gx = g.x0 + g.w * CGFloat(k) / CGFloat(cols)
                    v.move(to: CGPoint(x: gx, y: box.minY)); v.addLine(to: CGPoint(x: gx, y: box.maxY))
                    inner.stroke(v, with: .color(Color.white.opacity(0.05)), lineWidth: 0.5)
                }
                for k in 1..<rows {
                    var hLine = Path(); let gy = box.minY + g.h * CGFloat(k) / CGFloat(rows)
                    hLine.move(to: CGPoint(x: box.minX, y: gy)); hLine.addLine(to: CGPoint(x: box.maxX, y: gy))
                    inner.stroke(hLine, with: .color(Color.white.opacity(0.05)), lineWidth: 0.5)
                }
                ctx.stroke(boxPath, with: .color(Color.white.opacity(0.16)), lineWidth: 1)
                // handle lines
                if e.wave == 0 {
                    var h1 = Path(); h1.move(to: CGPoint(x: g.X(0), y: g.Y(0))); h1.addLine(to: CGPoint(x: g.X(e.x1), y: g.Y(e.y1)))
                    var h2 = Path(); h2.move(to: CGPoint(x: g.X(1), y: g.Y(1))); h2.addLine(to: CGPoint(x: g.X(e.x2), y: g.Y(e.y2)))
                    ctx.stroke(h1, with: .color(Theme.cyan.opacity(0.8)), lineWidth: 2)
                    ctx.stroke(h2, with: .color(Theme.cyan.opacity(0.8)), lineWidth: 2)
                }
                // the curve
                var curve = Path()
                for k in 0...160 {
                    let x = Double(k) / 160
                    let pt = CGPoint(x: g.X(x), y: g.Y(e.eval(x)))
                    if k == 0 { curve.move(to: pt) } else { curve.addLine(to: pt) }
                }
                let on = piece?.ease != nil
                let shade = GraphicsContext.Shading.linearGradient(
                    Gradient(colors: [Theme.cyan, Theme.blue]),
                    startPoint: CGPoint(x: g.X(0), y: g.Y(0)), endPoint: CGPoint(x: g.X(1), y: g.Y(1)))
                ctx.stroke(curve, with: on ? shade : GraphicsContext.Shading.color(Color.white.opacity(0.4)),
                           style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                // playhead: where the current source position sits on this piece's curve
                var px = 0.0
                if let p = piece, p.span > 0 {
                    let u = min(max((player.progress - p.from) / (p.to - p.from), 0), 1)
                    var err = Double.infinity
                    for k in 0...200 { let x = Double(k) / 200; let d = abs(e.eval(x) - u); if d < err { err = d; px = x } }
                }
                var head = Path(); head.move(to: CGPoint(x: g.X(px), y: box.minY)); head.addLine(to: CGPoint(x: g.X(px), y: box.maxY))
                ctx.stroke(head, with: .color(NV.orange), lineWidth: 2)
                // the two end points
                let r: CGFloat = 6
                for (ex, ey) in [(0.0, 0.0), (1.0, 1.0)] {
                    let dot = CGRect(x: g.X(ex) - r, y: g.Y(ey) - r, width: 2 * r, height: 2 * r)
                    ctx.fill(Path(ellipseIn: dot), with: .color(Theme.cyan))
                }
            }
            .frame(width: size.width, height: size.height)

            Text(String(format: "(%.2f)", piece?.from ?? 0)).font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundColor(Color.white.opacity(0.75))
                .position(x: g.X(0), y: g.Y(0) + 20)
            Text(String(format: "(%.2f)", piece?.to ?? 1)).font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundColor(Color.white.opacity(0.75))
                .position(x: g.X(1), y: g.Y(1) - 20)

            menuButton.position(x: 20, y: g.Y(1) - 14)
            premadeButton.position(x: size.width - 100, y: size.height - 22)

            if e.wave == 0 {
                handle(1, g, e)
                handle(2, g, e)
            }
        }
        .frame(width: size.width, height: size.height)
        .coordinateSpace(name: "curvePanel")
    }

    private var premadeButton: some View {
        Button { Haptic.tap(); showPremade = true } label: {
            HStack(spacing: 7) {
                Image(systemName: "square.grid.2x2.fill").font(.system(size: 13, weight: .bold))
                Text("Premade Graphs").font(.system(size: 14, weight: .bold, design: .rounded))
            }
            .foregroundColor(.white).padding(.horizontal, 14).frame(height: 34)
            .background(Theme.grad, in: Capsule())
        }.buttonStyle(PressStyle())
    }

    private var menuButton: some View {
        Menu {
            Button("Reset to linear") { setWhole(Ease.linear) }
            Button("Flip ease in / ease out") {
                let e = ease
                setWhole(Ease(x1: 1 - e.x2, y1: 1 - e.y2, x2: 1 - e.x1, y2: 1 - e.y1, wave: e.wave))
            }
            Button("Use the Speed graph instead") {
                if let i = index { timeline.checkpoint(); timeline.setEase(at: i, nil, defaultSeconds: 0) }
            }
        } label: {
            Image(systemName: "line.3.horizontal").font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                .frame(width: 32, height: 32).background(Color.white.opacity(0.1), in: Circle())
        }
    }

    private func setWhole(_ e: Ease) {
        guard let i = index else { return }
        Haptic.tick()
        timeline.checkpoint()
        timeline.setEase(at: i, e, defaultSeconds: sourceSeconds)
    }

    private func handle(_ which: Int, _ g: BoxGeo, _ e: Ease) -> some View {
        let hx = which == 1 ? e.x1 : e.x2
        let hy = which == 1 ? e.y1 : e.y2
        return Circle().fill(Color.white)
            .overlay(Circle().stroke(Theme.grad, lineWidth: 3))
            .frame(width: 20, height: 20)
            .padding(14).contentShape(Circle())
            .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("curvePanel"))
                .onChanged { v in
                    onInteract(true)
                    guard let idx = index else { return }
                    if !dragging { dragging = true; timeline.checkpoint() }
                    let x = min(max(g.xValue(v.location.x), 0), 1)
                    let y = min(max(g.yValue(v.location.y), yLo), yHi)
                    var n = piece?.ease ?? Ease.linear
                    if which == 1 { n.x1 = x; n.y1 = y } else { n.x2 = x; n.y2 = y }
                    timeline.setEase(at: idx, n, defaultSeconds: sourceSeconds)
                }
                .onEnded { _ in dragging = false; onInteract(false) })
            .position(x: g.X(hx), y: g.Y(hy))
    }

    // MARK: duration (only while a curve is on) and the clip timeline strip

    @ViewBuilder private var durationRow: some View {
        if let i = index, let p = piece, p.ease != nil {
            HStack(spacing: 10) {
                Text("Duration").font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundColor(Color.white.opacity(0.6))
                Slider(value: Binding(get: { p.seconds }, set: { timeline.setSeconds(at: i, $0) }),
                       in: 0.3...max(sourceSeconds * 4, 8),
                       onEditingChanged: { began in if began { timeline.checkpoint() }; onInteract(began) }).tint(Theme.cyan)
                Text(String(format: "%.1fs", p.seconds)).font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundColor(.white).frame(width: 46, alignment: .trailing)
            }
            .padding(.horizontal, 4)
        }
    }

    private var timelineStrip: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let x = w * CGFloat(player.progress)
            ZStack(alignment: .topLeading) {
                NV.well
                Rectangle().fill(Theme.grad).opacity(0.22).frame(width: x)
                ForEach(0..<9, id: \.self) { k in
                    Rectangle().fill(Theme.cyan.opacity(0.7))
                        .frame(width: 2, height: k == 4 ? 14 : 8)
                        .position(x: w * CGFloat(k + 1) / 10, y: 40 - (k == 4 ? 7 : 4))
                }
                Text(timecode(0)).font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundColor(Color.white.opacity(0.7)).position(x: 40, y: 13)
                Text(timecode(player.duration / 2)).font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundColor(Color.white.opacity(0.7)).position(x: w / 2, y: 13)
                Text(timecode(player.duration)).font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundColor(Color.white.opacity(0.7)).position(x: w - 42, y: 13)
                Rectangle().fill(NV.orange).frame(width: 2, height: 40).position(x: x, y: 20)
                Circle().fill(NV.orange).frame(width: 9, height: 9).position(x: x, y: 4)
            }
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    onInteract(true)
                    player.seek(min(max(Double(v.location.x / max(w, 1)), 0), 1))
                }
                .onEnded { _ in onInteract(false) })
        }
        .frame(height: 40)
    }
}
