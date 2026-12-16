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

/// Flowframes: AI frame interpolation / fps boost / uniform slow-mo. It ignores the project's speed edits on purpose: it renders the clip
/// as is (optionally slowed by a flat factor) with its own timeline and curve, so its preview and export do not depend on the Twixtor page.
struct FlowframesPage: View {
    @EnvironmentObject var player: PlayerModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var job = ExportJob()
    @StateObject private var flatCurve = SpeedCurve()
    @StateObject private var flatTimeline = Timeline()
    @State private var opts = ExportOptions.flowframes
    @State private var slow = 1.0
    @State private var center = 0.3

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 10) {
                        if job.running || job.resultURL != nil {
                            ExportRunView(job: job) { job.resultURL = nil }
                        } else {
                            previewSection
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
        .foregroundColor(.white)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { center = player.progress }
        .onChange(of: slow) { v in setSlow(v) }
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
        LivePreviewView(url: player.url, curve: flatCurve, timeline: flatTimeline, options: opts, center: $center)
    }

    private var rateSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            exportLabel("Interpolation factor / target fps")
            SegmentedChips(options: [("Source", 0.0), ("2×", -2.0), ("3×", -3.0), ("4×", -4.0), ("60", 60.0), ("120", 120.0)], selection: $opts.outputFPS)
            exportLabel("Uniform slow motion")
            SegmentedChips(options: [("1×", 1.0), ("½×", 0.5), ("¼×", 0.25), ("⅛×", 0.125)], selection: $slow)
            Text("2×, 3× and 4× multiply the source frame rate. A slow-mo factor stretches the clip evenly and synthesizes the frames in between.")
                .font(.system(size: 11)).opacity(0.5)
        }
    }

    private var modelSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            exportLabel("AI model")
            SegmentedChips(options: [("RIFE v4 (general)", ExportOptions.Mode.rife), ("RIFE anime", ExportOptions.Mode.anime)], selection: $opts.mode)
            exportLabel("Quality")
            SegmentedChips(options: ExportOptions.Quality.allCases.map { ($0.rawValue, $0) }, selection: $opts.quality)
            Text(exportQualityNote(opts.quality)).font(.system(size: 11)).opacity(0.5)
            ExportToggle(title: "Use GPU (experimental)", isOn: $opts.useGPU, sub: "Only in the GPU build, and usually SLOWER than CPU on this app. Leave off unless you are testing.")
        }
    }

    private var cutSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            exportLabel("Scene cuts")
            ExportToggle(title: "Scene-cut protection", isOn: $opts.sceneCuts, sub: "Hard cuts, flashes and whip-cuts hold a frame instead of morphing between unrelated shots.")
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
            ExportToggle(title: "Auto-detect held frames", isOn: $opts.autoDedupe, sub: "De-duplicates by itself when the clip is drawn on 2s/3s. Removes the stutter, keeps every unique drawing.")
            ExportToggle(title: "De-duplicate frames", isOn: $opts.dedupe, sub: "Force it on even if no held frames are detected.")
            ExportToggle(title: "Lock camera pans", isOn: $opts.panLock, sub: "Pans move as one rigid layer, so lines stay straight and clouds do not stretch.")
        }
    }

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            exportLabel("Output")
            ExportToggle(title: "Include audio", isOn: $opts.includeAudio, sub: "Follows the slow-mo factor.")
        }
    }

    private var exportButton: some View {
        Button {
            guard let url = player.url else { return }
            Haptic.thud()
            job.start(url: url, curve: flatCurve, timeline: flatTimeline, options: opts)
        } label: {
            Text("Export with Flowframes").font(.system(size: 16, weight: .bold)).foregroundColor(.white)
                .frame(maxWidth: .infinity).padding(.vertical, 13)
                .background(player.hasVideo ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.09)),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(PressStyle())
        .disabled(!player.hasVideo)
        .padding(.top, 4)
    }

    private func setSlow(_ s: Double) {
        let v = log10(s)                       // speed graph keys are log10(speed): 0.25x = -0.6
        flatCurve.preset([(0, v), (1, v)])
    }
}
