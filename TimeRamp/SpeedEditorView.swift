import SwiftUI

struct SpeedEditorView: View {
    @EnvironmentObject var curve: SpeedCurve
    @EnvironmentObject var player: PlayerModel
    @EnvironmentObject var timeline: Timeline
    var onClose: () -> Void
    @State private var selected: UUID?
    @State private var preset = 0
    @State private var showExport = false

    private let presets: [(String, [(Double, Double)])] = [
        ("Normal", [(0, 0), (1, 0)]),
        ("Slow-mo", [(0, 0), (0.35, -0.6), (0.65, -0.6), (1, 0)]),
        ("Ramp up", [(0, -0.5), (0.3, -0.5), (0.7, 0.8), (1, 0)]),
        ("Hero", [(0, 0), (0.2, 0), (0.4, -0.7), (0.6, -0.7), (0.8, 0.6), (1, 0)]),
        ("Pulse", [(0, 0), (0.25, 0.5), (0.5, -0.5), (0.75, 0.5), (1, 0)]),
    ]

    var canDelete: Bool {
        guard let s = selected, let i = curve.keys.firstIndex(where: { $0.id == s }) else { return false }
        return i > 0 && i < curve.keys.count - 1
    }

    var body: some View {
        let src = player.duration > 0 ? player.duration : 10
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 16) {
                HStack {
                    roundButton("chevron.down", action: onClose)
                    Spacer()
                    Text("Time Remap").font(.system(size: 18, weight: .bold, design: .rounded))
                    Spacer()
                    Button { player.pause(); Haptic.tap(); showExport = true } label: {
                        Text("Export").font(.system(size: 14, weight: .bold, design: .rounded)).foregroundColor(.white)
                            .padding(.horizontal, 16).padding(.vertical, 9)
                            .background(player.hasVideo ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.09)), in: Capsule())
                    }.buttonStyle(PressStyle()).disabled(!player.hasVideo).opacity(player.hasVideo ? 1 : 0.4)
                }
                ZStack {
                    PlayerView(player: player.player)
                    if !player.hasVideo {
                        VStack(spacing: 8) {
                            Image(systemName: "film").font(.system(size: 30, weight: .light))
                            Text("Import a clip from Home").font(.system(size: 14, weight: .medium, design: .rounded))
                        }.foregroundColor(.white.opacity(0.4))
                    }
                }
                .frame(height: 240).background(Theme.card)
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

                HStack(alignment: .firstTextBaseline) {
                    Text(String(format: "%.2f×", curve.speed(at: player.progress)))
                        .font(.system(size: 38, weight: .heavy, design: .rounded)).monospacedDigit()
                        .foregroundStyle(Theme.grad)
                        .contentTransition(.numericText())
                        .animation(.easeOut(duration: 0.12), value: Int(curve.speed(at: player.progress) * 100))
                    Spacer()
                    Text(String(format: "%.1fs → %.1fs", src, timeline.outputDuration(curve: curve, source: src)))
                        .font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundColor(.white.opacity(0.5))
                }

                SpeedGraphView(curve: curve, progress: $player.progress, selected: $selected, onScrub: { player.seek($0) })

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(presets.enumerated()), id: \.offset) { i, p in
                            Button {
                                Haptic.tick(); preset = i; selected = nil; curve.preset(p.1)
                            } label: {
                                Text(p.0).font(.system(size: 14, weight: .semibold, design: .rounded))
                                    .padding(.horizontal, 16).padding(.vertical, 9)
                                    .background(preset == i ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.09)), in: Capsule())
                                    .foregroundColor(.white)
                            }.buttonStyle(PressStyle())
                        }
                    }
                }

                HStack(spacing: 8) {
                    actionChip("Split", "scissors") { timeline.split(at: player.progress) }
                    actionChip("Reverse", "arrow.left.arrow.right") { timeline.reverse(at: player.progress) }
                    actionChip("Freeze", "snowflake") { timeline.freeze(at: player.progress) }
                    actionChip("Delete", "trash") { timeline.delete(at: player.progress) }
                }
                if !timeline.isTrivial {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(timeline.summaryChips.enumerated()), id: \.offset) { _, c in
                                Text(c).font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(Color.white.opacity(0.09), in: Capsule())
                            }
                        }
                    }
                    Text("Preview follows the speed graph only. Reverse and freeze appear in the export.")
                        .font(.system(size: 11)).foregroundColor(.white.opacity(0.4))
                }

                HStack(spacing: 24) {
                    roundButton("arrow.counterclockwise") { Haptic.tap(); preset = 0; selected = nil; curve.reset(); timeline.reset() }
                    roundButton("minus.diamond", enabled: canDelete) {
                        if let s = selected { curve.remove(s); selected = nil; Haptic.thud() }
                    }
                    Button { Haptic.thud(); player.toggle() } label: {
                        Image(systemName: player.playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 26, weight: .bold)).foregroundColor(.white)
                            .frame(width: 68, height: 68).background(Theme.grad, in: Circle())
                            .shadow(color: Theme.blue.opacity(0.5), radius: 14, y: 6)
                    }.buttonStyle(PressStyle())
                    roundButton("plus.diamond") { if let id = curve.add(at: player.progress) { selected = id; Haptic.thud() } }
                    roundButton("scope") { selected = nil; Haptic.tick() }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.top, 8)
        }
        .sheet(isPresented: $showExport) {
            ExportSheet().environmentObject(curve).environmentObject(player).environmentObject(timeline)
        }
    }

    func actionChip(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button { Haptic.tap(); action() } label: {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                Text(title).font(.system(size: 13, weight: .semibold, design: .rounded))
            }
            .foregroundColor(.white).frame(maxWidth: .infinity).padding(.vertical, 10)
            .background(Color.white.opacity(0.09), in: Capsule())
        }.buttonStyle(PressStyle())
    }

    func roundButton(_ name: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 17, weight: .semibold)).foregroundColor(.white)
                .frame(width: 44, height: 44).background(Color.white.opacity(0.09), in: Circle())
        }.buttonStyle(PressStyle()).opacity(enabled ? 1 : 0.35).disabled(!enabled)
    }
}
