import SwiftUI

struct SpeedEditorView: View {
    @EnvironmentObject var curve: SpeedCurve
    @EnvironmentObject var player: PlayerModel
    @EnvironmentObject var timeline: Timeline
    var onClose: () -> Void
    @State private var selected: UUID?
    @State private var preset = 0
    @State private var showExport = false
    @State private var saved = false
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

    private var src: Double { player.duration > 0 ? player.duration : 10 }

    var body: some View {
        ZStack {
            AppBackdrop()
            // Header and transport stay pinned; everything between scrolls, so extra rows can never push the Export button off screen.
            VStack(spacing: 0) {
                header.padding(.horizontal, 10).padding(.top, 2).padding(.bottom, 6)
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 14) {
                        previewCard
                        modeContent
                        actionRow
                        pieceSection
                    }
                    .padding(.horizontal, 16).padding(.bottom, 12)
                }
                .scrollDisabled(graphBusy)

                controls.padding(.horizontal, 6).padding(.top, 4).padding(.bottom, 6)
            }
        }
        .onChange(of: curve.keys) { _ in player.invalidate() }
        .onChange(of: timeline.pieces) { _ in player.invalidate() }
        .sheet(isPresented: $showExport) {
            ExportSheet().environmentObject(curve).environmentObject(player).environmentObject(timeline)
        }
    }

    // MARK: body pieces (kept small so the compiler can type-check each one quickly)

    private var previewCard: some View {
        ZStack {
            Color.black
            if let img = player.previewImage {
                Image(decorative: img, scale: 1).resizable().scaledToFit()
            }
            previewStatus
            if player.hasVideo {
                // Playback is a fast preview of the timing only. RIFE / optical-flow frames and motion blur are rendered at export.
                VStack {
                    HStack {
                        Text("Timing preview · effects render on export")
                            .font(.system(size: 9, weight: .semibold)).foregroundColor(Color.white.opacity(0.75))
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(Color.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        Spacer()
                    }
                    Spacer()
                }.padding(6)
            }
        }
        .frame(height: editMode == 0 ? 210 : 220)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: editMode == 0 ? 0 : 24, style: .continuous))
        .padding(.horizontal, editMode == 0 ? -16 : 0)
    }

    @ViewBuilder private var previewStatus: some View {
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

    @ViewBuilder private var modeContent: some View {
        if editMode == 0 {
            CurveEditorView(onInteract: { graphBusy = $0 }, onBack: { editMode = 1 })
                .padding(.horizontal, -16).padding(.top, -14)
        } else {
            speedSection
        }
    }

    private var readoutRow: some View {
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
    }

    private var speedSection: some View {
        VStack(spacing: 14) {
            readoutRow
            curveWarning
            SegmentedChips(options: [("Curve", 0), ("Speed", 1)], selection: $editMode)
            SpeedGraphView(curve: curve, progress: $player.progress, selected: $selected, onScrub: { player.seek($0) }, onInteract: { graphBusy = $0 })
            presetRow
        }
    }

    /// A piece with a curve ignores the speed graph. Say so, instead of letting speed edits silently do nothing.
    @ViewBuilder private var curveWarning: some View {
        if timeline.pieces.contains(where: { $0.ease != nil }) {
            Text("A curve is on for part of this clip, so the speed graph is ignored there. In Curve, open the menu and choose \"Use the Speed graph instead\" to hand control back.")
                .font(.system(size: 11, weight: .medium)).foregroundColor(Theme.cyan)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8).background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private var presetRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(presets.enumerated()), id: \.offset) { i, p in
                    presetChip(i, p.0, p.1)
                }
            }
        }
    }

    private func presetChip(_ i: Int, _ name: String, _ keys: [(Double, Double)]) -> some View {
        let fill: AnyShapeStyle = preset == i ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.09))
        return Button {
            Haptic.tick(); preset = i; selected = nil; curve.preset(keys)
        } label: {
            Text(name).font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .foregroundColor(Color.primary)
        }.buttonStyle(PressStyle())
    }

    private var actionRow: some View {
        let p = player.progress
        let onBoundary = timeline.pieces.contains { abs($0.from - p) < 0.004 || abs($0.to - p) < 0.004 }
        return HStack(spacing: 8) {
            actionChip("Split", "scissors", enabled: !onBoundary) { timeline.splitAction(at: p) }
            actionChip("Reverse", "arrow.left.arrow.right") { timeline.reverseSelected(orAt: p) }
            actionChip("Freeze", "snowflake") { timeline.freezeAction(at: p) }
            Rectangle().fill(Color.white.opacity(0.18)).frame(width: 1, height: 28)
            actionChip("Delete", "trash", enabled: timeline.pieces.count > 1, tint: Color.gray) { timeline.deleteSelected(orAt: p) }
                .frame(width: 96)
        }
    }

    @ViewBuilder private var pieceSection: some View {
        if !timeline.isTrivial {
            // Tap a piece to select it. Reverse, Freeze (+0.5 s) and Delete then act on that piece.
            VStack(spacing: 14) {
                pieceChips
                if timeline.selectedPiece?.kind == .freeze {
                    HStack(spacing: 8) {
                        actionChip("−0.5 s", "minus") { timeline.adjustFreeze(by: -0.5) }
                        actionChip("+0.5 s", "plus") { timeline.adjustFreeze(by: 0.5) }
                    }
                }
                Text("The preview plays your edit: speed graph, curve, split, reverse and freeze. RIFE frames and motion blur appear in the export. The reset button undoes all edits.")
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.4)).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var pieceChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(timeline.chips) { c in
                    pieceChip(c)
                }
            }
        }
    }

    private func pieceChip(_ c: Timeline.Chip) -> some View {
        let fill: AnyShapeStyle = timeline.selectedID == c.id ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.09))
        return Button {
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
            Text(c.text).font(.system(size: 11, weight: .semibold))
                .foregroundColor(Color.primary)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }.buttonStyle(PressStyle())
    }

    var header: some View {
        HStack {
            roundButton("chevron.down", action: onClose)
            Spacer()
            Text("Time Remap").font(.system(size: 16, weight: .bold))
            Spacer()
            Button(saved ? "Saved" : "Save Project") {
                saved = ProjectStore.saveRemap(player, curve, timeline); Haptic.tap()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { saved = false }
            }.font(.system(size: 13, weight: .bold)).foregroundColor(Color.primary)
            Button { player.pause(); Haptic.tap(); showExport = true } label: {
                Text("Export").font(.system(size: 13, weight: .bold)).foregroundColor(Color.primary)
                    .padding(.horizontal, 14).frame(height: 32)
                    .background(player.hasVideo ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.09)), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }.buttonStyle(PressStyle()).disabled(!player.hasVideo).opacity(player.hasVideo ? 1 : 0.4)
        }
    }

    var controls: some View {
        HStack(spacing: 0) {
            toolButton("arrow.counterclockwise") { Haptic.tap(); preset = 0; selected = nil; curve.reset(); timeline.reset() }
            toolButton("minus.diamond", enabled: canDelete) {
                if let s = selected { curve.remove(s); selected = nil; Haptic.thud() }
            }
            Button { Haptic.thud(); player.toggle() } label: {
                Image(systemName: player.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .bold)).foregroundColor(Color.primary)
                    .frame(width: 58, height: 32)
                    .background(Theme.grad, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(PressStyle()).frame(maxWidth: .infinity)
            toolButton("plus.diamond") { if let id = curve.add(at: player.progress) { selected = id; Haptic.thud() } else { Haptic.tick() } }
            toolButton("scope") { selected = nil; Haptic.tick() }
        }
    }

    func toolButton(_ name: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 18, weight: .regular)).foregroundColor(Color.primary)
                .frame(maxWidth: .infinity).frame(height: 32)
        }.buttonStyle(PressStyle()).opacity(enabled ? 1 : 0.35).disabled(!enabled)
    }

    func actionChip(_ title: String, _ icon: String, enabled: Bool = true, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button { Haptic.tap(); action() } label: {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                Text(title).font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(tint ?? .white).frame(maxWidth: .infinity).padding(.vertical, 13)
            .background((tint ?? .white).opacity(tint == nil ? 0.09 : 0.16), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }.buttonStyle(PressStyle()).opacity(enabled ? 1 : 0.35).disabled(!enabled)
    }

    func roundButton(_ name: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 15, weight: .semibold)).foregroundColor(Color.primary)
                .frame(width: 34, height: 32).background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }.buttonStyle(PressStyle()).opacity(enabled ? 1 : 0.35).disabled(!enabled)
    }
}
