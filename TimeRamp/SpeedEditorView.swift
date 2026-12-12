import SwiftUI

struct SpeedEditorView: View {
    @EnvironmentObject var curve: SpeedCurve
    @EnvironmentObject var player: PlayerModel
    @EnvironmentObject var timeline: Timeline
    var onClose: () -> Void
    @State private var selected: UUID?
    @State private var preset = 0
    @State private var showExport = false
    @State private var graphBusy = false
    @State private var editMode = 0      // 0 = curve (value graph), 1 = speed graph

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
            // Header and transport stay pinned; everything between scrolls, so extra rows can never push the Export button off screen.
            VStack(spacing: 0) {
                header.padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 8)
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 14) {
                        ZStack {
                            Color.black
                            if let img = player.previewImage {
                                Image(decorative: img, scale: 1).resizable().scaledToFit()
                            }
                            if player.loading {
                                VStack(spacing: 8) {
                                    ProgressView().tint(Theme.cyan)
                                    Text("Preparing preview…").font(.system(size: 13, weight: .medium, design: .rounded))
                                }.foregroundColor(.white.opacity(0.6))
                            } else if !player.hasVideo {
                                VStack(spacing: 8) {
                                    Image(systemName: "film").font(.system(size: 30, weight: .light))
                                    Text("Import a clip from Home").font(.system(size: 14, weight: .medium, design: .rounded))
                                }.foregroundColor(.white.opacity(0.4))
                            }
                        }
                        .frame(height: editMode == 0 ? 140 : 220).background(Theme.card)
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

                        if editMode == 1 {
                            HStack(alignment: .firstTextBaseline) {
                                Text(String(format: "%.2f×", player.speedNow))
                                    .font(.system(size: 38, weight: .heavy, design: .rounded)).monospacedDigit()
                                    .foregroundStyle(Theme.grad)
                                    .contentTransition(.numericText())
                                    .animation(.easeOut(duration: 0.12), value: Int(player.speedNow * 100))
                                Spacer()
                                Text(String(format: "%.1fs → %.1fs", src, timeline.outputDuration(curve: curve, source: src)))
                                    .font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundColor(.white.opacity(0.5))
                            }

                            SegmentedChips(options: [("Curve", 0), ("Speed", 1)], selection: $editMode)
                        }
                        if editMode == 0 {
                            CurveEditorView(onInteract: { graphBusy = $0 }, onBack: { editMode = 1 })
                                .padding(.horizontal, -16)
                        } else {
                            SpeedGraphView(curve: curve, progress: $player.progress, selected: $selected, onScrub: { player.seek($0) }, onInteract: { graphBusy = $0 })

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

                        }

                        HStack(spacing: 8) {
                            actionChip("Split", "scissors") { timeline.splitAction(at: player.progress) }
                            actionChip("Reverse", "arrow.left.arrow.right") { timeline.reverseSelected(orAt: player.progress) }
                            actionChip("Freeze", "snowflake") { timeline.freezeAction(at: player.progress) }
                            actionChip("Delete", "trash") { timeline.deleteSelected(orAt: player.progress) }
                        }

                        if !timeline.isTrivial {
                            // Tap a piece to select it. Reverse, Freeze (+0.5 s) and Delete then act on that piece.
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(timeline.chips) { c in
                                        Button {
                                            Haptic.tick()
                                            if timeline.selectedID == c.id {
                                                timeline.selectedID = nil
                                            } else {
                                                timeline.selectedID = c.id
                                                if let pc = timeline.pieces.first(where: { $0.id == c.id }), pc.kind == .play {
                                                    player.seek(min(pc.from, pc.to))
                                                }
                                            }
                                        } label: {
                                            Text(c.text).font(.system(size: 12, weight: .semibold, design: .rounded))
                                                .foregroundColor(.white)
                                                .padding(.horizontal, 12).padding(.vertical, 7)
                                                .background(timeline.selectedID == c.id ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.09)), in: Capsule())
                                        }.buttonStyle(PressStyle())
                                    }
                                }
                            }
                            if timeline.selectedPiece?.kind == .freeze {
                                HStack(spacing: 8) {
                                    actionChip("−0.5 s", "minus") { timeline.adjustFreeze(by: -0.5) }
                                    actionChip("+0.5 s", "plus") { timeline.adjustFreeze(by: 0.5) }
                                }
                            }
                            Text("The preview plays your edit: speed graph, split, reverse and freeze. RIFE frames and motion blur appear in the export. The reset button undoes all edits.")
                                .font(.system(size: 11)).foregroundColor(.white.opacity(0.4)).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, 16).padding(.bottom, 12)
                }
                .scrollDisabled(graphBusy)

                controls.padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 10)
            }
        }
        .onChange(of: curve.keys) { _ in player.invalidate() }
        .onChange(of: timeline.pieces) { _ in player.invalidate() }
        .sheet(isPresented: $showExport) {
            ExportSheet().environmentObject(curve).environmentObject(player).environmentObject(timeline)
        }
    }

    var header: some View {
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
    }

    var controls: some View {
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
            roundButton("plus.diamond") { if let id = curve.add(at: player.progress) { selected = id; Haptic.thud() } else { Haptic.tick() } }
            roundButton("scope") { selected = nil; Haptic.tick() }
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
