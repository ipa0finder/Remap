import SwiftUI

extension ExportOptions {
    /// Flowframes defaults: AI interpolation, 60 fps, clip played as is.
    static var flowframes: ExportOptions {
        var o = ExportOptions()
        o.mode = .rife
        o.outputFPS = 60
        o.aiOnlyWhenSlow = false
        o.motionBlur = false
        return o
    }

    /// Twixtor defaults: optical-flow synthesis along the project's speed graph / curve, source frame rate.
    static var twixtor: ExportOptions {
        var o = ExportOptions()
        o.mode = .flow
        o.outputFPS = 0
        return o
    }
}

/// Flowframes: AI frame interpolation / fps boost. It renders the project's edit (curve, speed graph, splits, freezes), like Twixtor.
/// The slow-motion factor only stretches this export and never writes to the project's curve.
struct FlowframesPage: View {
    @EnvironmentObject var player: PlayerModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var job = ExportJob()
    @EnvironmentObject var curve: SpeedCurve
    @EnvironmentObject var timeline: Timeline
    @State private var opts: ExportOptions
    @State private var autoShare = false
    init() {
        var o = ExportOptions.flowframes
        o.autoModel = false
        o.precut = true
        o.mode = .rife
        o.useGPU = RIFEInterpolator.gpuAvailable()     // the GPU build runs the networks several times faster
        _opts = State(initialValue: o)
    }

    var body: some View {
        ZStack {
            AppBackdrop()
            VStack(spacing: 0) {
                topBar
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 10) {
                        if job.running || job.resultURL != nil || job.errorText != nil {
                            ExportRunView(job: job) { job.resultURL = nil }
                        } else {
                            JustExportButton(job: job, opts: opts, armed: $autoShare)
                            previewSection
                            timeMapReadout
                            rateSection
                            modelSection
                            cutSection
                            heldSection
                            outputSection
                            exportButton
                        }
                    }
                    .padding(12)
                }
            }
        }
        .foregroundColor(Color.primary)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { player.pause() }
        .modifier(AutoShare(job: job, armed: $autoShare))
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            Button { Haptic.tap(); job.cancel(); dismiss() } label: {
                Image(systemName: "arrow.left").font(.system(size: 17, weight: .semibold)).frame(width: 40, height: 34)
            }.buttonStyle(PressStyle())
            Text("Flowframes").font(.system(size: 17, weight: .bold))
            Spacer()
            Text("AI interpolation").font(.system(size: 11, weight: .semibold)).opacity(0.7).padding(.trailing, 8)
        }
        .padding(.horizontal, 4).padding(.vertical, 4).frame(maxWidth: .infinity).background(Theme.grad)
    }

    private var previewSection: some View {
        LivePreviewView(url: player.url, curve: curve, timeline: timeline, options: opts,
                        center: Binding(get: { player.progress }, set: { player.seek($0) }))
    }

    @ViewBuilder private var timeMapReadout: some View {
        if let t = player.timingSummary() {
            let k = opts.speedScale
            VStack(alignment: .leading, spacing: 3) {
                Text(String(format: "Time map in use: %.1fs source → %.1fs output, speed %.2f–%.2f×", player.duration, t.out / k, t.lo * k, t.hi * k))
                    .font(.system(size: 12, weight: .semibold)).foregroundColor(Theme.cyan)
                Text(timeline.describe()).font(.system(size: 10, weight: .medium)).opacity(0.5)
            }
        }
    }

    private var rateSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            exportLabel("Interpolation factor / target fps")
            SegmentedChips(options: [("Source", 0.0), ("2×", -2.0), ("3×", -3.0), ("4×", -4.0), ("60", 60.0), ("120", 120.0), ("240", 240.0)], selection: $opts.outputFPS)
            exportLabel("Uniform slow motion")
            SegmentedChips(options: [("1×", 1.0), ("½×", 0.5), ("¼×", 0.25), ("⅛×", 0.125)], selection: $opts.speedScale)
            Text("2×, 3× and 4× multiply the source frame rate. A slow-mo factor stretches your whole edit evenly (freezes too) without changing your curve or speed graph.")
                .font(.system(size: 11)).opacity(0.5)
        }
    }

    private var modelSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            exportLabel("AI model")
            SegmentedChips(options: [("RIFE 4.25", ExportOptions.Mode.rife)], selection: $opts.mode)
            exportLabel("Quality")
            SegmentedChips(options: ExportOptions.Quality.allCases.map { ($0.rawValue, $0) }, selection: $opts.quality)
            Text(exportQualityNote(opts.quality)).font(.system(size: 11)).opacity(0.5)
            ExportToggle(title: "Use GPU", isOn: $opts.useGPU, sub: "Runs the networks on the GPU, several times faster. Only in the GPU build.")
        }
    }

    private var cutSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            exportLabel("Scene cuts")
            ExportToggle(title: "Scene-cut protection", isOn: $opts.sceneCuts, sub: "Hard cuts, flashes and whip-cuts hold a frame instead of morphing between unrelated shots.")
            ExportToggle(title: "Hold fast drawing swaps", isOn: $opts.holdSwaps, sub: "Holds a frame when drawings change very fast. Can make busy action step: leave off for smooth motion.")
            if opts.sceneCuts {
                HStack {
                    Text("Sensitivity").font(.system(size: 12)).opacity(0.6)
                    Slider(value: Binding(get: { 0.45 - opts.cutSensitivity }, set: { opts.cutSensitivity = 0.45 - $0 }), in: 0.05...0.40).tint(Theme.cyan)
                }
            }
        }
    }

    private var heldSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            exportLabel("Held frames (anime on 2s / 3s)")
            HoldRanges(holds: $opts.holds)
            Toggle("Hold new drawings (stops ghosting)", isOn: $opts.holdRedraws).font(.system(size: 14))
            Toggle("Save frames around cuts (audit)", isOn: $opts.auditCuts).font(.system(size: 14))
            ExportToggle(title: "Precut: strip dead frames first", isOn: $opts.precut, sub: "Removes duplicate and non-moving frames before the AI runs, then paces the unique drawings evenly. Best for anime on 2s/3s, with 120 or 240 fps.")
            ExportToggle(title: "Auto-detect held frames", isOn: $opts.autoDedupe, sub: "De-duplicates by itself when the clip is drawn on 2s/3s. Removes the stutter, keeps every unique drawing.")
            ExportToggle(title: "De-duplicate frames", isOn: $opts.dedupe, sub: "Force it on even if no held frames are detected.")
            ExportToggle(title: "Lock camera pans", isOn: $opts.panLock, sub: "Pans move as one rigid layer, so lines stay straight and clouds do not stretch.")
        }
    }

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            exportLabel("Output")
            TailControls(curve: curve, opts: $opts)
            ExportToggle(title: "Include audio", isOn: $opts.includeAudio, sub: "Follows your project's edit and the slow-mo factor.")
        }
    }

    private var exportButton: some View {
        Button {
            guard let url = player.url else { return }
            Haptic.thud()
            job.start(url: url, curve: curve, timeline: timeline, options: opts)
        } label: {
            Text("Export with Flowframes").font(.system(size: 16, weight: .bold)).foregroundColor(Color.primary)
                .frame(maxWidth: .infinity).padding(.vertical, 13)
                .background(player.hasVideo ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.09)), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(PressStyle()).disabled(!player.hasVideo)
        .padding(.top, 4)
    }
}

/// Lock impact shots: pick a start and end, and no AI frames are made in between.
struct HoldRanges: View {
    @Binding var holds: [ClosedRange<Double>]
    @EnvironmentObject private var player: PlayerModel
    @State private var start = 0.0
    @State private var end = 0.1

    private func time(_ f: Double) -> String { String(format: "%.2fs", f * player.duration) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Hold shots (no AI)").font(.system(size: 14, weight: .bold))
            Text("Start \(time(start))").font(.caption)
            Slider(value: $start, in: 0...1)
            Text("End \(time(end))").font(.caption)
            Slider(value: $end, in: 0...1)
            HStack {
                Button("Add hold") { holds.append(min(start, end)...max(start, end)) }
                Button("Bypass whole clip") { holds = [0...1] }
            }.buttonStyle(.bordered)
            ForEach(Array(holds.enumerated()), id: \.offset) { i, r in
                Button("Remove \(time(r.lowerBound)) to \(time(r.upperBound))") { holds.remove(at: i) }.font(.caption)
            }
        }
        .foregroundColor(Color.primary)
    }
}
