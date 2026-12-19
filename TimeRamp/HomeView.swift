import SwiftUI
import PhotosUI

enum ArtKind { case bezier, circuit, run, camcorder, gauge, crt, velocity, convert, depth }

struct Tool: Identifiable {
    let id = UUID()
    let title: String, kind: ArtKind, live: Bool
}

private let row1 = [Tool(title: "Time\nRemap", kind: .bezier, live: true),
                    Tool(title: "Depth\nMap", kind: .depth, live: false)]

private let ice = Color(red: 0.361, green: 0.882, blue: 0.902)   // #5CE1E6
private let sky = Color(red: 0.22, green: 0.714, blue: 1.0)      // #38B6FF

struct HomeView: View {
    @EnvironmentObject var player: PlayerModel
    @State private var pick: PhotosPickerItem?
    @EnvironmentObject var curve: SpeedCurve
    @EnvironmentObject var timeline: Timeline
    @State private var editor = false
    @State private var choosing = false
    @State private var flowPage = false
    @State private var toast: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 8) {
                    header.padding(.horizontal, 12).padding(.bottom, 10)
                    HStack(spacing: 8) { ForEach(row1) { tile($0, width: nil) } }.padding(.horizontal, 12)
                    sectionHeader("New").padding(.top, 14)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(0..<5, id: \.self) { PhotoCard(palette: palettes[$0 % palettes.count], w: 112, h: 150, labels: true) }
                        }.padding(.horizontal, 12)
                    }
                    sectionHeader("Highlight").padding(.top, 10)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(0..<5, id: \.self) { PhotoCard(palette: palettes[($0 + 2) % palettes.count], w: 124, h: 124, labels: false) }
                        }.padding(.horizontal, 12)
                    }
                }
                .padding(.top, 8).padding(.bottom, 48)
            }
            if editor {
                SpeedEditorView(onClose: closeEditor).transition(.move(edge: .bottom)).zIndex(1)
            }
            if choosing {
                WorkflowChoiceView(
                    onRemap: { withAnimation(.spring(response: 0.5, dampingFraction: 0.88)) { choosing = false; editor = true } },
                    onFlow: { choosing = false; flowPage = true },
                    onClose: { withAnimation(.easeOut(duration: 0.2)) { choosing = false } })
                    .transition(.opacity).zIndex(3)
            }
            if let t = toast {
                Text(t).font(.system(size: 14, weight: .medium))
                    .padding(.horizontal, 18).padding(.vertical, 11)
                    .background(Color(white: 0.16), in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 36)
                    .transition(.move(edge: .bottom).combined(with: .opacity)).zIndex(2)
            }
        }
        .fullScreenCover(isPresented: $flowPage) {
            NavigationStack {
                FlowframesPage(workflow: true) { url in
                    player.load(url); flowPage = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { withAnimation { editor = true } }
                }
            }
            .environmentObject(curve).environmentObject(timeline).environmentObject(player).preferredColorScheme(.dark)
        }
        .onChange(of: pick) { item in
            Task { if let m = try? await item?.loadTransferable(type: Movie.self) { player.load(m.url); Haptic.thud() } }
        }
    }

    var header: some View {
        HStack {
            PhotosPicker(selection: $pick, matching: .videos) {
                Image(systemName: "camera").font(.system(size: 22, weight: .light)).foregroundColor(ice)
                    .overlay(alignment: .topTrailing) { if player.hasVideo { Circle().fill(sky).frame(width: 7, height: 7).offset(x: 3, y: -2) } }
            }
            Spacer()
            Text("TimeRamp").font(.system(size: 25, weight: .heavy)).italic()
                .foregroundStyle(LinearGradient(colors: [.white, ice], startPoint: .leading, endPoint: .trailing))
            Spacer()
            HStack(spacing: 16) {
                Image(systemName: "diamond.fill").font(.system(size: 17)).foregroundColor(ice)
                ZStack {
                    Image(systemName: "hexagon").font(.system(size: 24, weight: .light))
                    Circle().stroke(lineWidth: 1.6).frame(width: 9, height: 9)
                }.foregroundColor(ice)
            }
        }
    }

    func tile(_ t: Tool, width: CGFloat?) -> some View {
        Button { open(t) } label: {
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [ice, sky], startPoint: .topLeading, endPoint: .bottomTrailing)
                GeometryReader { g in
                    TileArt(kind: t.kind).frame(width: g.size.width * 0.42, height: g.size.height * 0.8)
                        .position(x: g.size.width * 0.79, y: g.size.height * 0.56)
                }
                Text(t.title).font(.system(size: 14, weight: .medium)).foregroundColor(.white)
                    .multilineTextAlignment(.leading).lineLimit(2)
                    .padding(.top, 11).padding(.leading, 12)
            }
            .frame(width: width, height: 96)
            .frame(maxWidth: width == nil ? CGFloat.infinity : nil)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(PressStyle())
    }

    func sectionHeader(_ s: String) -> some View {
        HStack {
            Text(s).font(.system(size: 21, weight: .bold)).foregroundColor(.white)
            Spacer()
        }.padding(.horizontal, 12)
    }

    func open(_ t: Tool) {
        Haptic.tap()
        if t.live {
            if player.hasVideo { withAnimation(.easeOut(duration: 0.2)) { choosing = true } }
            else { withAnimation(.spring(response: 0.5, dampingFraction: 0.88)) { editor = true } }
        } else {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { toast = "\(t.title.replacingOccurrences(of: "\n", with: " ")) is coming soon" }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { withAnimation(.easeOut(duration: 0.25)) { toast = nil } }
        }
    }

    func closeEditor() {
        Haptic.tap(); player.pause()
        withAnimation(.spring(response: 0.5, dampingFraction: 0.9)) { editor = false }
    }
}

let palettes: [[Color]] = [
    [Color(red: 0.98, green: 0.62, blue: 0.35), Color(red: 0.3, green: 0.15, blue: 0.38)],
    [Color(red: 0.3, green: 0.6, blue: 0.42), Color(red: 0.04, green: 0.12, blue: 0.1)],
    [Color(red: 0.35, green: 0.45, blue: 0.85), Color(red: 0.07, green: 0.05, blue: 0.2)],
    [Color(red: 0.92, green: 0.38, blue: 0.6), Color(red: 0.1, green: 0.04, blue: 0.22)],
]

struct PhotoCard: View {
    let palette: [Color]; let w: CGFloat; let h: CGFloat; let labels: Bool
    var art: some View {
        ZStack {
            LinearGradient(colors: palette, startPoint: .top, endPoint: .bottom)
            Circle().fill(palette[0].opacity(0.85)).frame(width: w * 0.38).offset(y: -h * 0.1)
            Ellipse().fill(Color.black.opacity(0.6)).frame(width: w * 1.5, height: h * 0.4).offset(y: h * 0.4)
        }.frame(width: w, height: h)
    }
    var body: some View {
        ZStack(alignment: .top) {
            art
            if labels {
                art.saturation(0).brightness(-0.08).mask(alignment: .leading) { Rectangle().frame(width: w / 2) }
                Rectangle().fill(Color.white.opacity(0.7)).frame(width: 1)
                HStack { tag("Before"); Spacer(); tag("After") }.padding(5)
            } else {
                Image(systemName: "play.fill").font(.system(size: 10)).foregroundColor(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).padding(7)
            }
        }
        .frame(width: w, height: h).clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
    func tag(_ s: String) -> some View {
        Text(s).font(.system(size: 9, weight: .semibold)).foregroundColor(.white)
            .padding(.horizontal, 5).padding(.vertical, 2).background(Color.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 2))
    }
}

struct TileArt: View {
    let kind: ArtKind
    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 100
            let ox = (size.width - 100 * s) / 2, oy = (size.height - 100 * s) / 2
            let col = Color.white.opacity(0.62)
            let st = StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
            func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
            func line(_ pts: [(CGFloat, CGFloat)], close: Bool = false) {
                var p = Path(); p.move(to: P(pts[0].0, pts[0].1))
                for q in pts.dropFirst() { p.addLine(to: P(q.0, q.1)) }
                if close { p.closeSubpath() }
                ctx.stroke(p, with: .color(col), style: st)
            }
            func dot(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, fill: Bool = false) {
                let p = Path(ellipseIn: CGRect(x: P(x, y).x - r * s, y: P(x, y).y - r * s, width: 2 * r * s, height: 2 * r * s))
                if fill { ctx.fill(p, with: .color(col)) } else { ctx.stroke(p, with: .color(col), style: st) }
            }
            func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) {
                ctx.stroke(Path(roundedRect: CGRect(x: P(x, y).x, y: P(x, y).y, width: w * s, height: h * s), cornerRadius: r * s), with: .color(col), style: st)
            }
            func label(_ t: String, _ x: CGFloat, _ y: CGFloat, _ sz: CGFloat) {
                ctx.draw(Text(t).font(.system(size: sz, weight: .bold)).foregroundColor(col), at: P(x, y))
            }
            func polar(_ r: CGFloat, _ deg: CGFloat) -> (CGFloat, CGFloat) {
                let rad = deg * CGFloat.pi / 180
                return (50 + r * cos(rad), 66 + r * sin(rad))
            }
            switch kind {
            case .bezier:
                var p = Path(); p.move(to: P(6, 82)); p.addCurve(to: P(94, 20), control1: P(46, 86), control2: P(50, 16))
                ctx.stroke(p, with: .color(col), style: st)
                line([(94, 20), (70, 38)]); line([(6, 82), (28, 62)])
                dot(6, 82, 5); dot(94, 20, 5); dot(48, 50, 4, fill: true)
            case .circuit:
                line([(0, 22), (40, 22), (55, 38), (100, 38)]); line([(0, 50), (30, 50), (45, 65), (100, 65)]); line([(20, 82), (60, 82), (72, 70)])
                dot(100, 38, 3); dot(100, 65, 3); dot(72, 70, 3)
            case .run:
                dot(58, 18, 8); line([(58, 28), (50, 58)]); line([(57, 36), (72, 46), (84, 38)]); line([(57, 36), (42, 44), (32, 54)])
                line([(50, 58), (66, 72), (62, 92)]); line([(50, 58), (36, 76), (20, 72)])
                line([(2, 34), (22, 34)]); line([(8, 50), (26, 50)]); line([(2, 66), (18, 66)])
            case .camcorder:
                box(12, 30, 58, 42, 5); line([(70, 42), (90, 30), (90, 72), (70, 60)], close: true); box(22, 18, 22, 12, 2)
                label("HD", 41, 51, 16)
            case .gauge:
                var p = Path(); var a: CGFloat = 180
                while a <= 360 {
                    let pt = polar(40, a); let q = P(pt.0, pt.1)
                    if a == 180 { p.move(to: q) } else { p.addLine(to: q) }
                    a += 6
                }
                ctx.stroke(p, with: .color(col), style: st)
                var ang: CGFloat = 200
                while ang <= 340 { line([polar(32, ang), polar(40, ang)]); ang += 30 }
                line([(50, 66), (70, 42)]); dot(50, 66, 4, fill: true); label("FPS", 50, 84, 13)
            case .crt:
                box(12, 28, 76, 52, 8); line([(38, 28), (28, 12)]); line([(62, 28), (72, 12)]); line([(30, 88), (70, 88)])
                for y in [42, 54, 66] as [CGFloat] {
                    var p = Path(); var x: CGFloat = 22
                    while x <= 78 {
                        let phase: CGFloat = (x - 22) / 14 * 2 * CGFloat.pi
                        let q = P(x, y + 3 * sin(phase))
                        if x == 22 { p.move(to: q) } else { p.addLine(to: q) }
                        x += 2
                    }
                    ctx.stroke(p, with: .color(col), style: st)
                }
            case .velocity:
                for x in [22, 46, 70] as [CGFloat] { line([(x, 24), (x + 18, 50), (x, 76)]) }
            case .convert:
                line([(10, 34), (86, 34)]); line([(72, 20), (88, 34), (72, 48)]); line([(90, 68), (14, 68)]); line([(28, 54), (12, 68), (28, 82)])
            case .depth:
                line([(50, 10), (88, 30), (88, 70), (50, 90), (12, 70), (12, 30)], close: true)
                line([(12, 30), (50, 50), (88, 30)]); line([(50, 50), (50, 90)])
            }
        }
    }
}
