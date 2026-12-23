import SwiftUI

struct SpeedGraphView: View {
    @ObservedObject var curve: SpeedCurve
    @Binding var progress: Double
    @Binding var selected: UUID?
    var onScrub: (Double) -> Void
    var onInteract: (Bool) -> Void = { _ in }

    @State private var zoom: CGFloat = 1
    @State private var baseZoom: CGFloat = 1
    @State private var snapped = false
    private let H: CGFloat = 210
    private let ruler: CGFloat = 28
    private let levels: [Double] = [0.1, 0.25, 0.5, 1, 2, 4, 10]

    private func px(_ t: Double, _ v: Double, _ W: CGFloat) -> CGPoint {
        CGPoint(x: t * W, y: ruler + (1 - (v + 1) / 2) * H)
    }
    private func unpx(_ p: CGPoint, _ W: CGFloat) -> (Double, Double) {
        (min(max(p.x / W, 0), 1), min(max(1 - 2 * (p.y - ruler) / H, -1), 1))
    }

    var body: some View {
        VStack(spacing: 8) {
            graphCard
            HStack(spacing: 6) {
                let key = curve.keys.first { $0.id == selected }
                chip("Easy Ease", enabled: key != nil) { if let k = key { curve.easyEase(k.id) } }
                chip(key?.broken == true ? "Handles: broken" : "Handles: linked", on: key?.broken == true, enabled: key != nil) { if let k = key { curve.toggleBreak(k.id) } }
                chip("Lock duration", on: curve.lockDuration) { curve.lockDuration.toggle() }
            }
        }
    }

    private func chip(_ title: String, on: Bool = false, enabled: Bool = true, _ action: @escaping () -> Void) -> some View {
        Button { Haptic.tick(); action() } label: {
            Text(title).font(.system(size: 12, weight: .semibold)).frame(maxWidth: .infinity).padding(.vertical, 9)
                .background(on ? Theme.cyan.opacity(0.35) : Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(PressStyle()).opacity(enabled ? 1 : 0.4).disabled(!enabled)
    }

    private var graphCard: some View {
        GeometryReader { geo in
            let W = geo.size.width * zoom
            ScrollView(.horizontal, showsIndicators: false) { graph(W).frame(width: W, height: H + ruler) }
                .simultaneousGesture(MagnificationGesture()
                    .onChanged { zoom = min(max(baseZoom * $0, 1), 8) }
                    .onEnded { _ in baseZoom = zoom })
        }
        .frame(height: H + ruler)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    func graph(_ W: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            Canvas { ctx, size in
                for i in 0...20 {
                    let x = CGFloat(i) / 20 * size.width
                    var p = Path(); p.move(to: CGPoint(x: x, y: ruler - (i % 5 == 0 ? 10 : 5))); p.addLine(to: CGPoint(x: x, y: ruler))
                    ctx.stroke(p, with: .color(.white.opacity(0.25)), lineWidth: 1)
                }
                for s in levels {
                    let y = px(0, log10(s), W).y
                    var p = Path(); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: size.width, y: y))
                    ctx.stroke(p, with: .color(.white.opacity(s == 1 ? 0.3 : 0.07)), style: StrokeStyle(lineWidth: 1, dash: s == 1 ? [] : [3, 5]))
                    ctx.draw(Text(String(format: "%g×", s)).font(.system(size: 10, weight: .medium, design: .rounded)).foregroundColor(.white.opacity(0.4)),
                             at: CGPoint(x: 8, y: y - 8), anchor: .leading)
                }
                var c = Path()
                for i in 0...300 {
                    let t = Double(i) / 300
                    let pt = px(t, curve.value(at: t), W)
                    i == 0 ? c.move(to: pt) : c.addLine(to: pt)
                }
                var area = c
                let y1 = px(0, 0, W).y
                area.addLine(to: CGPoint(x: size.width, y: y1)); area.addLine(to: CGPoint(x: 0, y: y1)); area.closeSubpath()
                ctx.fill(area, with: .linearGradient(Gradient(colors: [Theme.cyan.opacity(0.22), Theme.blue.opacity(0.04)]),
                                                     startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                ctx.stroke(c, with: .color(Theme.cyan.opacity(0.28)), style: StrokeStyle(lineWidth: 9, lineCap: .round, lineJoin: .round))
                ctx.stroke(c, with: .linearGradient(Gradient(colors: [Theme.cyan, Theme.blue]), startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)),
                           style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                for k in curve.keys where k.id == selected {
                    if k.id != curve.keys.first?.id {
                        var l = Path(); l.move(to: px(k.t, k.v, W)); l.addLine(to: px(k.t + k.inH.dt, k.v + k.inH.dv, W))
                        ctx.stroke(l, with: .color(.white.opacity(0.5)), lineWidth: 1.2)
                    }
                    if k.id != curve.keys.last?.id {
                        var l = Path(); l.move(to: px(k.t, k.v, W)); l.addLine(to: px(k.t + k.outH.dt, k.v + k.outH.dv, W))
                        ctx.stroke(l, with: .color(.white.opacity(0.5)), lineWidth: 1.2)
                    }
                }
                var ph = Path(); let x = progress * W
                ph.move(to: CGPoint(x: x, y: 0)); ph.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(ph, with: .color(.orange), lineWidth: 2)
                ctx.fill(Path(ellipseIn: CGRect(x: x - 6, y: ruler - 6, width: 12, height: 12)), with: .color(.orange))
            }
            .allowsHitTesting(false)

            Color.clear.contentShape(Rectangle()).frame(width: W, height: H).padding(.top, ruler)
                .gesture(SpatialTapGesture().onEnded { e in
                    if let id = curve.add(at: Double(e.location.x / W)) { selected = id; Haptic.thud() } else { selected = nil }
                })

            Color.clear.contentShape(Rectangle()).frame(width: W, height: ruler)
                .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("g")).onChanged {
                    onInteract(true)
                    onScrub(min(max(Double($0.location.x / W), 0), 1))
                }.onEnded { _ in onInteract(false) })

            ForEach(curve.keys) { k in
                if k.id == selected {
                    if k.id != curve.keys.first?.id { handleDot(k, out: false, W) }
                    if k.id != curve.keys.last?.id { handleDot(k, out: true, W) }
                }
                ZStack {
                    Color.clear.frame(width: 44, height: 44).contentShape(Circle())
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(k.id == selected ? Color.primary : Theme.cyan)
                        .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).stroke(Color.black, lineWidth: 2))
                        .frame(width: 15, height: 15).rotationEffect(.degrees(45))
                        .scaleEffect(k.id == selected ? 1.3 : 1)
                        .animation(.spring(response: 0.25, dampingFraction: 0.6), value: selected)
                }
                .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("g")).onChanged { g in
                    onInteract(true)
                    if selected != k.id { selected = k.id; Haptic.tick() }
                    var (t, v) = unpx(g.location, W)
                    let near = abs(v) < 0.045
                    if near { v = 0 }
                    if near != snapped { snapped = near; if near { Haptic.tick() } }
                    curve.move(k.id, t: t, v: v)
                }.onEnded { _ in onInteract(false) })
                .onTapGesture(count: 2) { curve.remove(k.id); selected = nil; Haptic.thud() }
                .position(px(k.t, k.v, W))
            }
        }
        .frame(width: W, height: H + ruler)
        .coordinateSpace(name: "g")
    }

    func handleDot(_ k: Keyframe, out: Bool, _ W: CGFloat) -> some View {
        let h = out ? k.outH : k.inH
        return Circle().fill(Color.orange).overlay(Circle().stroke(Color.black, lineWidth: 2))
            .frame(width: 14, height: 14).padding(14).contentShape(Circle())
            .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("g")).onChanged { g in
                onInteract(true)
                let (t, v) = unpx(g.location, W)
                curve.setHandle(k.id, out: out, dt: t - k.t, dv: v - k.v)
            }.onEnded { _ in onInteract(false) })
            .position(px(k.t + h.dt, k.v + h.dv, W))
    }
}
