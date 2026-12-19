import SwiftUI

/// Twixtor: velocity time-remapping. The speed graph or Bezier curve maps output time to source time (SpeedCurveMapper, the single
/// source of truth), and in-between frames are synthesized along it by optical flow. This page edits the project's own curve, so what
/// you change here is what Home and the exporter use.
struct TwixtorPage: View {
    @EnvironmentObject var curve: SpeedCurve
    @EnvironmentObject var player: PlayerModel
    @EnvironmentObject var timeline: Timeline
    @Environment(\.dismiss) private var dismiss
    @StateObject private var job = ExportJob()
    @State private var opts = ExportOptions.twixtor
    @State private var autoShare = false
    @State private var graphMode = 0            // 0 = Bezier curve editor, 1 = speed graph
    @State private var selected: UUID?
    @State private var graphBusy = false
    @State private var preset = 0

    private let speedPresets: [(String, [(Double, Double)])] = [
        ("Normal", [(0, 0), (1, 0)]),
        ("Slow-mo", [(0, 0), (0.35, -0.6), (0.65, -0.6), (1, 0)]),
        ("Ramp up", [(0, -0.5), (0.3, -0.5), (0.7, 0.8), (1, 0)]),
        ("Hero", [(0, 0), (0.2, 0), (0.4, -0.7), (0.6, -0.7), (0.8, 0.6), (1, 0)]),
        ("Pulse", [(0, 0), (0.25, 0.5), (0.5, -0.5), (0.75, 0.5), (1, 0)]),
    ]

    private var centerBinding: Binding<Double> {
        Binding(get: { player.progress }, set: { player.seek($0) })
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 10) {
                        if job.running || job.resultURL != nil || job.errorText != nil {
                            ExportRunView(job: job) { job.resultURL = nil }
                        } else {
                            JustExportButton(job: job, opts: opts, armed: $autoShare)
                            LivePreviewView(url: player.url, curve: curve, timeline: timeline, options: opts, center: centerBinding)
                            timeMapSection
                            synthSection
                            blurSection
                            outputSection
                            exportButton
                        }
                    }
                    .padding(12)
                }
                .scrollDisabled(graphBusy)
            }
        }
        .foregroundColor(.white)
        .modifier(AutoShare(job: job, armed: $autoShare))
        .onChange(of: opts.mode) { m in
            opts.autoModel = false
            if m == .rife || m == .anime { opts.aiOnlyWhenSlow = true; opts.useGPU = RIFEInterpolator.gpuAvailable() }
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            Button { Haptic.tap(); job.cancel(); dismiss() } label: {
                Image(systemName: "arrow.left").font(.system(size: 17, weight: .semibold)).frame(width: 40, height: 34)
            }.buttonStyle(PressStyle())
            Text("Twixtor").font(.system(size: 17, weight: .bold))
            Spacer()
            Text("Speed ramp").font(.system(size: 11, weight: .semibold)).opacity(0.7).padding(.trailing, 8)
        }
        .padding(.horizontal, 4).padding(.vertical, 4).frame(maxWidth: .infinity).background(Theme.grad)
    }

    // MARK: time map: Bezier curve editor + speed graph (+ premade graphs inside the curve editor)

    private var timeMapSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            exportLabel("Time map: output time to source time")
            SegmentedChips(options: [("Bezier curve", 0), ("Speed graph", 1)], selection: $graphMode)
            if graphMode == 0 {
                CurveEditorView(onInteract: { graphBusy = $0 }, onBack: { graphMode = 1 })
                    .padding(.horizontal, -12)
            } else {
                SpeedGraphView(curve: curve, progress: $player.progress, selected: $selected, onScrub: { player.seek($0) }, onInteract: { graphBusy = $0 })
                speedPresetRow
            }
            timeMapReadout
        }
    }

    /// What the export will follow, read from the same time map the preview plays. A curve that is on must show a speed range that is not 1.00 to 1.00.
    @ViewBuilder private var timeMapReadout: some View {
        if let t = player.timingSummary() {
            let curveOn = timeline.pieces.contains { $0.ease != nil }
            let frames = Int(t.out * 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(String(format: "Time map in use: %.1fs source → %.1fs output, speed %.2f–%.2f×", player.duration, t.out, t.lo, t.hi))
                    .font(.system(size: 12, weight: .semibold)).foregroundColor(Theme.cyan)
                Text(timeline.describe()).font(.system(size: 10, weight: .medium)).opacity(0.5)
                Text(curveOn ? "A curve is on. At the clip's frame rate that is about \(frames) output frames." : "No curve is on: the speed graph is in control.")
                    .font(.system(size: 11)).opacity(0.55)
                if curveOn && abs(t.hi - t.lo) < 0.02 && abs(t.hi - 1) < 0.02 {
                    Text("The curve shows no speed change. Pick a graph with Premade Graphs or drag a handle, then check this line again.")
                        .font(.system(size: 11, weight: .semibold)).foregroundColor(.orange)
                }
            }
        }
    }

    private var speedPresetRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(speedPresets.enumerated()), id: \.offset) { i, p in
                    speedPresetChip(i, p.0, p.1)
                }
            }
        }
    }

    private func speedPresetChip(_ i: Int, _ name: String, _ keys: [(Double, Double)]) -> some View {
        let fill: AnyShapeStyle = preset == i ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.09))
        return Button {
            Haptic.tick(); preset = i; selected = nil; curve.preset(keys)
        } label: {
            Text(name).font(.system(size: 13, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 7)
                .background(fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }.buttonStyle(PressStyle())
    }

    // MARK: motion-warp / optical-flow controls

    private var synthSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            exportLabel("Interpolation mode")
            SegmentedChips(options: [("Optical flow", ExportOptions.Mode.flow), ("AI (RIFE)", ExportOptions.Mode.anime), ("Frame blend", ExportOptions.Mode.blend)], selection: Binding(get: { opts.mode == .rife ? .anime : opts.mode }, set: { opts.mode = $0 }))
            Text(opts.mode == .rife || opts.mode == .anime ? "AI runs only on the slow-motion parts of your ramp. Fast parts keep the clean source frames." : "Fast optical flow on the CPU and Vision. No neural network.")
                .font(.system(size: 12)).foregroundColor(Color.white.opacity(0.55))
            if opts.mode == .flow {
                sliderRow("Vector smoothing", $opts.flowSmooth, "Pulls noisy flow onto the camera move so lines stay rigid.")
                sliderRow("Edge preservation", $opts.flowEdge, "Mismatched pixels fall back to the nearer frame sooner: sharper edges, less ghosting.")
            }
            ExportToggle(title: "Lock camera pans", isOn: $opts.panLock, sub: "Whole-frame pans are shifted as one rigid layer.")
            ExportToggle(title: "Scene-cut protection", isOn: $opts.sceneCuts, sub: "Never warp or blur across a hard cut.")
            ExportToggle(title: "Hold fast drawing swaps", isOn: $opts.holdSwaps, sub: "Holds a frame when drawings change very fast. Can make busy action step: leave off for smooth motion.")
            ExportToggle(title: "Skip synthesis when speeding up", isOn: $opts.aiOnlyWhenSlow, sub: "Fast parts use the nearest source frame.")
            exportLabel("Output frame rate")
            SegmentedChips(options: [("Source", 0.0), ("2×", -2.0), ("4×", -4.0), ("30", 30.0), ("60", 60.0), ("120", 120.0)], selection: $opts.outputFPS)
            if opts.mode == .rife || opts.mode == .anime {
                exportLabel("AI model")
                SegmentedChips(options: [("RIFE anime", ExportOptions.Mode.anime), ("RIFE v4", ExportOptions.Mode.rife)], selection: $opts.mode)
            }
            exportLabel("Quality")
            SegmentedChips(options: ExportOptions.Quality.allCases.map { ($0.rawValue, $0) }, selection: $opts.quality)
            Text(exportQualityNote(opts.quality)).font(.system(size: 11)).opacity(0.5)
        }
    }

    private func sliderRow(_ title: String, _ value: Binding<Double>, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(String(format: "%.0f%%", value.wrappedValue * 100)).font(.system(size: 12, weight: .semibold)).monospacedDigit().opacity(0.6)
            }
            Slider(value: value, in: 0...1).tint(Theme.cyan)
            Text(sub).font(.system(size: 11)).opacity(0.5)
        }
    }

    private var blurSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            exportLabel("Motion blur")
            ExportToggle(title: "Motion blur", isOn: $opts.motionBlur, sub: "Each pixel is smeared along its own motion, scaled by speed. Frozen parts stay crisp.")
            if opts.motionBlur {
                HStack {
                    Text("Length \(Int(opts.shutterAngle))°").font(.system(size: 12)).opacity(0.6)
                    Slider(value: $opts.shutterAngle, in: 45...360, step: 15).tint(Theme.cyan)
                }
                SegmentedChips(options: ExportOptions.BlurDirection.allCases.map { ($0.rawValue, $0) }, selection: $opts.blurDirection)
                ExportToggle(title: "HD flow", isOn: $opts.blurHD, sub: "Slower, more accurate optical flow.")
            }
        }
    }

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            exportLabel("Output")
            TailControls(curve: curve, opts: $opts)
            ExportToggle(title: "Include audio", isOn: $opts.includeAudio, sub: "Follows the edit: reversed, silent on freezes, pitch follows speed.")
        }
    }

    private var exportButton: some View {
        Button {
            guard let url = player.url else { return }
            Haptic.thud()
            job.start(url: url, curve: curve, timeline: timeline, options: opts)
        } label: {
            Text("Export with Twixtor").font(.system(size: 16, weight: .bold)).foregroundColor(.white)
                .frame(maxWidth: .infinity).padding(.vertical, 13)
                .background(player.hasVideo ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.09)),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(PressStyle())
        .disabled(!player.hasVideo)
        .padding(.top, 4)
    }
}
