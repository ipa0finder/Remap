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
    static let well = Color.primary.opacity(0.08)
    static let track = Theme.card
    static let panel = Theme.card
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
            let pad: CGFloat = 5
            var path = Path()
            for k in 0...40 {
                let x = Double(k) / 40
                let y = (ease.eval(x) - lo) / (hi - lo)
                let pt = CGPoint(x: pad + CGFloat(x) * (size.width - 2 * pad), y: size.height - pad - CGFloat(y) * (size.height - 2 * pad))
                if k == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
            let ink: Color = on ? Theme.cyan : Color.primary.opacity(0.85)
            ctx.stroke(path, with: .color(ink), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(on ? Color.primary.opacity(0.08) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).stroke(on ? Theme.cyan : Color.clear, lineWidth: 1.5))
    }
}

/// One graph drawn as a small card: box, handle lines, the curve, and the GRAPH VALUE underneath.
private struct GraphCard: View {
    let ease: Ease
    let number: Int
    let on: Bool
    var body: some View {
        VStack(spacing: 6) {
            Canvas { ctx, size in
                let pad: CGFloat = 8
                let box = CGRect(x: pad, y: pad, width: size.width - 2 * pad, height: size.height - 2 * pad)
                ctx.fill(Path(roundedRect: box, cornerRadius: 4), with: .color(Color.black.opacity(0.45)))
                ctx.stroke(Path(roundedRect: box, cornerRadius: 4), with: .color(Color.primary.opacity(0.18)), lineWidth: 1)
                func pt(_ x: Double, _ y: Double) -> CGPoint {
                    CGPoint(x: box.minX + CGFloat(x) * box.width, y: box.maxY - CGFloat(y) * box.height)
                }
                var h1 = Path(); h1.move(to: pt(0, 0)); h1.addLine(to: pt(ease.x1, ease.y1))
                var h2 = Path(); h2.move(to: pt(1, 1)); h2.addLine(to: pt(ease.x2, ease.y2))
                ctx.stroke(h1, with: .color(Theme.cyan.opacity(0.55)), lineWidth: 1.2)
                ctx.stroke(h2, with: .color(Theme.cyan.opacity(0.55)), lineWidth: 1.2)
                var curve = Path()
                for k in 0...80 {
                    let x = Double(k) / 80
                    let p = pt(x, ease.eval(x))
                    if k == 0 { curve.move(to: p) } else { curve.addLine(to: p) }
                }
                let shade = GraphicsContext.Shading.linearGradient(
                    Gradient(colors: [Theme.cyan, Theme.blue]), startPoint: pt(0, 0), endPoint: pt(1, 1))
                ctx.stroke(curve, with: shade, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                for hp in [pt(ease.x1, ease.y1), pt(ease.x2, ease.y2)] {
                    ctx.fill(Path(ellipseIn: CGRect(x: hp.x - 3, y: hp.y - 3, width: 6, height: 6)), with: .color(Color.primary))
                }
            }
            .frame(height: 88)
            VStack(spacing: 1) {
                Text("Graph \(number)").font(.system(size: 12, weight: .bold)).foregroundColor(Color.primary)
                Text(String(format: "%.2f, %.2f, %.2f, %.2f", ease.x1, ease.y1, ease.x2, ease.y2))
                    .font(.system(size: 10, weight: .medium)).monospacedDigit().foregroundColor(Color.primary.opacity(0.55))
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(on ? 0.12 : 0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(on ? Theme.cyan : Color.clear, lineWidth: 1.5))
    }
}

/// Full page of every premade graph. Tapping one hands it back to the Curve Editor straight away.
struct PremadeGraphsView: View {
    let current: Ease?
    let onPick: (Ease) -> Void
    let onBack: () -> Void
    private let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]

    var body: some View {
        ZStack {
            AppBackdrop()
            VStack(spacing: 0) {
                bar
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 10) {
                        Text("Tap a graph to put it on the Curve Editor.")
                            .font(.system(size: 12, weight: .medium)).foregroundColor(Color.primary.opacity(0.55))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        LazyVGrid(columns: columns, spacing: 8) {
                            ForEach(premadeGraphs.indices, id: \.self) { i in
                                cell(i)
                            }
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 10)
                }
            }
        }
    }

    private var bar: some View {
        HStack(spacing: 8) {
            Button { Haptic.tap(); onBack() } label: {
                Image(systemName: "arrow.left").font(.system(size: 17, weight: .semibold)).foregroundColor(Color.primary)
                    .frame(width: 40, height: 34)
            }.buttonStyle(PressStyle())
            Text("Premade Graphs").font(.system(size: 17, weight: .bold)).foregroundColor(Color.primary)
            Spacer()
        }
        .padding(.horizontal, 4).padding(.vertical, 4)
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

/// Node Video's Curve Editor layout, compact and rectangular (full width, small controls, slim preset rail), in this app's blue.
struct CurveEditorView: View {
    @EnvironmentObject var timeline: Timeline
    @EnvironmentObject var player: PlayerModel
    var onInteract: (Bool) -> Void = { _ in }
    var onBack: () -> Void = {}

    private let yLo = -0.5
    private let yHi = 1.5
    private let panelH: CGFloat = 250
    private let railW: CGFloat = 36
    private let cell: CGFloat = 34          // height of every row and the square buttons
    @State private var dragging = false
    @State private var showPremade = false
    @State private var linkHandles = true

    private var index: Int? { timeline.targetIndex(at: player.progress) }
    private var piece: Piece? { index.map { timeline.pieces[$0] } }
    private var sourceSeconds: Double { max(player.duration, 0.1) * (piece?.span ?? 1) }
    private var ease: Ease { piece?.ease ?? Ease.linear }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            remapRow
            frameRow
            keyframeRow
            graphArea
            durationRow
            timelineStrip
        }
        .background(NV.panel)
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

    private func barIcon(_ name: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 16, weight: .semibold)).foregroundColor(Color.primary)
                .frame(width: 38, height: 30)
        }
        .buttonStyle(PressStyle()).opacity(enabled ? 1 : 0.4).disabled(!enabled)
    }

    private var titleBar: some View {
        HStack(spacing: 0) {
            barIcon("arrow.left") { Haptic.tap(); onBack() }
            Text("Curve Editor").font(.system(size: 16, weight: .bold)).foregroundColor(Color.primary)
            Spacer()
            barIcon("arrow.uturn.backward", enabled: timeline.undoCount > 0) { Haptic.tap(); timeline.undo() }
            barIcon("arrow.uturn.forward", enabled: timeline.redoCount > 0) { Haptic.tap(); timeline.redo() }
        }
        .padding(.horizontal, 4).frame(height: 30).frame(maxWidth: .infinity).background(Theme.grad)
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
        let fill: AnyShapeStyle = on ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.primary.opacity(0.14))
        return Button(action: action) {
            Image(systemName: name).font(.system(size: 16, weight: .semibold)).foregroundColor(Color.primary)
                .frame(width: cell, height: cell)
                .background(fill)
        }.buttonStyle(PressStyle())
    }

    private var remapRow: some View {
        HStack(spacing: 0) {
            squareButton("timer", on: piece?.ease != nil) { toggleCurve() }
            HStack(spacing: 10) {
                Image(systemName: "chart.xyaxis.line").font(.system(size: 14, weight: .semibold)).foregroundColor(Color.primary.opacity(0.7))
                Text("Time Remap").font(.system(size: 14, weight: .semibold)).foregroundColor(Color.primary)
                Spacer()
                Text(String(format: "%.2f×", player.speedNow))
                    .font(.system(size: 12, weight: .semibold)).monospacedDigit().foregroundColor(Color.primary.opacity(0.6))
                Text(timecode(player.progress * player.duration))
                    .font(.system(size: 14, weight: .semibold)).monospacedDigit().foregroundStyle(Theme.grad)
            }
            .padding(.horizontal, 12).frame(height: cell).frame(maxWidth: .infinity)
            .background(NV.well)
        }
    }

    private func stepButton(_ title: String, _ delta: Int) -> some View {
        Button { Haptic.tap(); player.stepFrame(delta) } label: {
            Text(title).font(.system(size: 12, weight: .bold)).foregroundColor(Color.primary)
                .frame(width: 46, height: 28)
                .background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }.buttonStyle(PressStyle())
    }

    /// Out timecode, source frame and live speed together, with exact frame stepping.
    private var frameRow: some View {
        HStack(spacing: 8) {
            stepButton("−1f", -1)
            Spacer(minLength: 0)
            Text("Out \(timecode(player.outputTimeNow))")
            Text("Src F\(player.sourceFrame)")
            Text(String(format: "%.2f×", player.speedNow)).foregroundColor(NV.orange)
            Spacer(minLength: 0)
            stepButton("+1f", 1)
        }
        .font(.system(size: 11, weight: .semibold)).monospacedDigit().foregroundColor(Color.primary.opacity(0.8))
        .padding(.horizontal, 8).frame(height: cell).background(NV.track)
    }

    // One horizontal plot rect for the graph box, the keyframe row and the ruler: left inset = rail + 40, right inset = 24.
    private var plotLeft: CGFloat { railW + 40 }
    private let plotRight: CGFloat = 24
    private func plotX(_ u: Double, _ totalWidth: CGFloat) -> CGFloat { plotLeft + CGFloat(u) * (totalWidth - plotLeft - plotRight) }
    private func plotU(_ x: CGFloat, _ totalWidth: CGFloat) -> Double { Double((x - plotLeft) / max(totalWidth - plotLeft - plotRight, 1)) }

    private var keyPositions: [Double] {
        var xs: [Double] = []
        for p in timeline.pieces { xs.append(p.from); xs.append(p.kind == .play ? p.to : p.from) }
        var uniq: [Double] = []
        for x in xs.sorted() where !uniq.contains(where: { abs($0 - x) < 0.004 }) { uniq.append(x) }
        return uniq
    }

    private func diamond(active: Bool) -> some View {
        let fill: AnyShapeStyle = active ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.clear)
        return Rectangle().fill(fill)
            .overlay(Rectangle().stroke(Color.primary.opacity(active ? 0 : 0.55), lineWidth: 1.2))
            .frame(width: 10, height: 10).rotationEffect(.degrees(45))
    }

    private var keyframeRow: some View {
        HStack(spacing: 0) {
            squareButton("plus") { Haptic.tap(); timeline.splitAction(at: player.progress) }
            GeometryReader { geo in
                let w = geo.size.width
                let W = w + cell                       // full editor width; this row starts after the square button
                ZStack(alignment: .topLeading) {
                    NV.track
                    Path { p in
                        p.move(to: CGPoint(x: plotX(0, W) - cell, y: 17))
                        p.addLine(to: CGPoint(x: plotX(1, W) - cell, y: 17))
                    }.stroke(Color.primary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [7, 6]))
                    Text("KeyFrames").font(.system(size: 11, weight: .semibold)).foregroundColor(Color.primary.opacity(0.8))
                        .padding(.horizontal, 5).background(NV.track).position(x: w / 2, y: 17)
                    ForEach(keyPositions.indices, id: \.self) { k in
                        let kp = keyPositions[k]
                        let act = piece.map { abs($0.from - kp) < 0.004 || abs($0.to - kp) < 0.004 } ?? false
                        let cx = plotX(kp, W) - cell
                        diamond(active: act).frame(width: 30, height: cell).contentShape(Rectangle())
                            .position(x: cx, y: 17).onTapGesture { Haptic.tap(); player.seek(kp) }
                        if abs(player.progress - kp) < 0.004 {
                            Circle().stroke(Theme.cyan, lineWidth: 1.5).frame(width: 22, height: 22).position(x: cx, y: 17)
                        }
                    }
                }
            }.frame(height: cell)
        }
    }

    // MARK: preset rail + value graph

    private var graphArea: some View {
        HStack(alignment: .top, spacing: 0) {
            presetColumn
            graphPanel
        }
        .frame(height: panelH).background(NV.panel)
    }

    private var presetColumn: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 4) {
                ForEach(curvePresets.indices, id: \.self) { i in
                    presetButton(i)
                }
            }.padding(.vertical, 6)
        }
        .frame(width: railW, height: panelH)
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
            PresetIcon(ease: e, on: on).frame(width: 28, height: 28)
        }.buttonStyle(PressStyle())
    }

    private var graphPanel: some View {
        GeometryReader { geo in
            let bw = max(geo.size.width - 40 - 24, 60)
            let bh = min(bw * 0.42, 124)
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
                let boxPath = Path(roundedRect: box, cornerRadius: 3)
                var inner = ctx
                inner.clip(to: boxPath)
                inner.fill(Path(box), with: .color(Color.black.opacity(0.4)))
                let cols = 28, rows = 12
                for k in 1..<cols {
                    var v = Path(); let gx = g.x0 + g.w * CGFloat(k) / CGFloat(cols)
                    v.move(to: CGPoint(x: gx, y: box.minY)); v.addLine(to: CGPoint(x: gx, y: box.maxY))
                    inner.stroke(v, with: .color(Color.primary.opacity(0.05)), lineWidth: 0.5)
                }
                for k in 1..<rows {
                    var hLine = Path(); let gy = box.minY + g.h * CGFloat(k) / CGFloat(rows)
                    hLine.move(to: CGPoint(x: box.minX, y: gy)); hLine.addLine(to: CGPoint(x: box.maxX, y: gy))
                    inner.stroke(hLine, with: .color(Color.primary.opacity(0.05)), lineWidth: 0.5)
                }
                ctx.stroke(boxPath, with: .color(Color.primary.opacity(0.3)), lineWidth: 1)
                // handle lines
                if e.wave == 0 {
                    var h1 = Path(); h1.move(to: CGPoint(x: g.X(0), y: g.Y(0))); h1.addLine(to: CGPoint(x: g.X(e.x1), y: g.Y(e.y1)))
                    var h2 = Path(); h2.move(to: CGPoint(x: g.X(1), y: g.Y(1))); h2.addLine(to: CGPoint(x: g.X(e.x2), y: g.Y(e.y2)))
                    ctx.stroke(h1, with: .color(Theme.cyan.opacity(0.8)), lineWidth: 1.5)
                    ctx.stroke(h2, with: .color(Theme.cyan.opacity(0.8)), lineWidth: 1.5)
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
                ctx.stroke(curve, with: on ? shade : GraphicsContext.Shading.color(Color.primary.opacity(0.45)),
                           style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                // playhead: where the current source position sits on this piece's curve
                var px = 0.0
                if let p = piece, p.span > 0 {
                    let u = min(max((player.progress - p.from) / (p.to - p.from), 0), 1)
                    var err = Double.infinity
                    for k in 0...200 { let x = Double(k) / 200; let d = abs(e.eval(x) - u); if d < err { err = d; px = x } }
                }
                var head = Path(); head.move(to: CGPoint(x: g.X(px), y: box.minY)); head.addLine(to: CGPoint(x: g.X(px), y: box.maxY))
                ctx.stroke(head, with: .color(NV.orange), lineWidth: 1.5)
                // the two end points
                let r: CGFloat = 4.5
                for (ex, ey) in [(0.0, 0.0), (1.0, 1.0)] {
                    let dot = CGRect(x: g.X(ex) - r, y: g.Y(ey) - r, width: 2 * r, height: 2 * r)
                    ctx.fill(Path(ellipseIn: dot), with: .color(Color.primary.opacity(0.7)))
                }
            }
            .frame(width: size.width, height: size.height)

            Text(String(format: "(%.2f)", piece?.from ?? 0)).font(.system(size: 11, weight: .medium)).foregroundColor(Color.primary.opacity(0.8))
                .position(x: g.X(0), y: g.Y(0) + 15)
            Text(String(format: "(%.2f)", piece?.to ?? 1)).font(.system(size: 11, weight: .medium)).foregroundColor(Color.primary.opacity(0.8))
                .position(x: g.X(1), y: g.Y(1) - 15)

            menuButton.position(x: 20, y: g.Y(1) - 4)
            premadeButton.position(x: size.width - 76, y: size.height - 18)

            // Axis semantics: the cyan line is POSITION in the source; slope = speed (orange badge).
            Text("SOURCE 0–100%").font(.system(size: 8, weight: .bold)).foregroundColor(Theme.cyan.opacity(0.7))
                .fixedSize().rotationEffect(.degrees(-90)).position(x: 30, y: size.height / 2)
            Text(String(format: "Speed %.2f×", player.speedNow)).font(.system(size: 10, weight: .bold)).monospacedDigit()
                .foregroundColor(.black).padding(.horizontal, 7).padding(.vertical, 2)
                .background(NV.orange, in: Capsule()).position(x: g.X(1) - 44, y: g.Y(1) + 14)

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
            HStack(spacing: 5) {
                Image(systemName: "square.grid.2x2.fill").font(.system(size: 11, weight: .bold))
                Text("Premade Graphs").font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(Color.primary).padding(.horizontal, 10).frame(height: 26)
            .background(Theme.grad, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }.buttonStyle(PressStyle())
    }

    private var menuButton: some View {
        Menu {
            Button("Reset to linear") { setWhole(Ease.linear) }
            Button("Flip ease in / ease out") {
                let e = ease
                setWhole(Ease(x1: 1 - e.x2, y1: 1 - e.y2, x2: 1 - e.x1, y2: 1 - e.y1, wave: e.wave))
            }
            Toggle("Link handles across keyframes", isOn: $linkHandles)
            Button("Use the Speed graph instead") {
                if let i = index { timeline.checkpoint(); timeline.setEase(at: i, nil, defaultSeconds: 0) }
            }
        } label: {
            Image(systemName: "line.3.horizontal").font(.system(size: 16, weight: .semibold)).foregroundColor(Color.primary)
                .frame(width: 30, height: 28)
        }
    }

    /// After Effects style continuous tangents. Two pieces share a keyframe; dragging the handle that touches it changes the speed through
    /// that keyframe, so the neighbour's matching handle is moved to keep the speed equal on both sides (no kink in the ramp).
    /// Speed through a keyframe = (source distance / seconds) x handle slope. Turn it off in the menu to break the tangents.
    private func linkNeighbour(_ i: Int, _ which: Int) {
        let ps = timeline.pieces
        let j = which == 2 ? i + 1 : i - 1
        guard j >= 0, j < ps.count, i < ps.count, ps[i].kind == .play, ps[j].kind == .play,
              let ei = ps[i].ease, let ej = ps[j].ease, ei.wave == 0, ej.wave == 0 else { return }
        let di = ps[i].to - ps[i].from
        let dj = ps[j].to - ps[j].from
        let ti = max(ps[i].seconds, 0.05)
        let tj = max(ps[j].seconds, 0.05)
        guard abs(di) > 0.0001, abs(dj) > 0.0001 else { return }
        var n = ej
        if which == 2 {
            // speed leaving piece i must equal the speed piece j starts with
            guard ei.x2 < 0.98 else { return }
            let v = di / ti * (1 - ei.y2) / (1 - ei.x2)
            n.y1 = min(max(ej.x1 * v * tj / dj, yLo), yHi)
        } else {
            // piece i is the later piece: the earlier piece j must end with the speed piece i starts with
            guard ei.x1 > 0.02, ej.x2 < 0.98 else { return }
            let v = di / ti * ei.y1 / ei.x1
            n.y2 = min(max(1 - (1 - ej.x2) * v * tj / dj, yLo), yHi)
        }
        timeline.setEase(at: j, n, defaultSeconds: ps[j].seconds)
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
        return Circle().fill(Color.primary)
            .overlay(Circle().stroke(Theme.grad, lineWidth: 2))
            .frame(width: 15, height: 15)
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
                    if linkHandles { linkNeighbour(idx, which) }
                }
                .onEnded { _ in dragging = false; onInteract(false) })
            .position(x: g.X(hx), y: g.Y(hy))
    }

    // MARK: duration (only while a curve is on) and the clip timeline strip

    @ViewBuilder private var durationRow: some View {
        if let i = index, let p = piece, p.ease != nil {
            HStack(spacing: 8) {
                Text("Duration").font(.system(size: 11, weight: .semibold)).foregroundColor(Color.primary.opacity(0.6))
                Slider(value: Binding(get: { p.seconds }, set: { timeline.setSeconds(at: i, $0) }),
                       in: 0.3...max(sourceSeconds * 4, 8),
                       onEditingChanged: { began in if began { timeline.checkpoint() }; onInteract(began) }).tint(Theme.cyan)
                Text(String(format: "%.1fs", p.seconds)).font(.system(size: 11, weight: .semibold)).monospacedDigit()
                    .foregroundColor(Color.primary).frame(width: 40, alignment: .trailing)
            }
            .padding(.horizontal, 10).frame(height: 28).background(NV.panel)
        }
    }

    private var timelineStrip: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let x = plotX(player.progress, w)
            ZStack(alignment: .topLeading) {
                NV.well
                Rectangle().fill(Theme.grad).opacity(0.25).frame(width: max(x - plotLeft, 0)).offset(x: plotLeft)
                ForEach(0..<9, id: \.self) { k in
                    Rectangle().fill(Theme.cyan.opacity(0.75))
                        .frame(width: 1.5, height: k == 4 ? 12 : 7)
                        .position(x: plotX(Double(k + 1) / 10, w), y: 36 - (k == 4 ? 6 : 3.5))
                }
                Text(timecode(0)).font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .foregroundColor(Color.primary.opacity(0.75)).position(x: plotX(0, w) + 29, y: 12)
                Text(timecode(player.duration / 2)).font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .foregroundColor(Color.primary.opacity(0.75)).position(x: plotX(0.5, w), y: 12)
                Text(timecode(player.duration)).font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .foregroundColor(Color.primary.opacity(0.75)).position(x: plotX(1, w) - 29, y: 12)
                Rectangle().fill(NV.orange).frame(width: 1.5, height: 36).position(x: x, y: 18)
                Circle().fill(NV.orange).frame(width: 7, height: 7).position(x: x, y: 3.5)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    onInteract(true)
                    var q = min(max(plotU(v.location.x, w), 0), 1)
                    // magnetic: snap to a keyframe within 8 pt
                    if let k = keyPositions.min(by: { abs(plotX($0, w) - v.location.x) < abs(plotX($1, w) - v.location.x) }),
                       abs(plotX(k, w) - v.location.x) < 8 { q = k }
                    player.seek(q)
                }
                .onEnded { _ in onInteract(false) })
        }
        .frame(height: 36)
    }
}
