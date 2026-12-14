import SwiftUI

struct ExportSheet: View {
    @EnvironmentObject var curve: SpeedCurve
    @EnvironmentObject var player: PlayerModel
    @EnvironmentObject var timeline: Timeline
    @StateObject private var job = ExportJob()
    @State private var opts = ExportOptions()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Export").font(.system(size: 22, weight: .bold, design: .rounded))
                    Spacer()
                    if !job.running { Button("Close") { dismiss() }.foregroundColor(Theme.cyan) }
                }
                if job.running { running } else if let url = job.resultURL { done(url) } else { options }
                Spacer(minLength: 0)
            }
            .padding(20).foregroundColor(.white)
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled(job.running)
    }

    var options: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                label("Frame synthesis")
                SegmentedChips(options: ExportOptions.Mode.allCases.map { ($0.rawValue, $0) }, selection: $opts.mode)
                Text("RIFE: AI frames, best for clean motion and anime on 2s. Optical flow: no AI, in-between frames are warped along the motion (Flowframes' flow mode, Twixtor style). Frame blend: plain cross-fade.").font(.footnote).opacity(0.5)
                label("Output frame rate")
                SegmentedChips(options: [("Source", 0.0), ("2×", -2.0), ("4×", -4.0), ("30", 30.0), ("60", 60.0), ("120", 120.0)], selection: $opts.outputFPS)
                Text("2× and 4× multiply the source frame rate. At Source with 1× speed there is nothing to synthesize.").font(.footnote).opacity(0.5)
                label("Quality (speed)")
                SegmentedChips(options: ExportOptions.Quality.allCases.map { ($0.rawValue, $0) }, selection: $opts.quality)
                Text(qualityNote).font(.footnote).opacity(0.5)
                if RIFEInterpolator.gpuAvailable() {
                    toggle("Use GPU", $opts.useGPU, "Much faster. Experimental in this build.")
                }
                toggle("Scene-cut & transition protection", $opts.sceneCuts, "Hard cuts, flashes and whip-cuts hold a frame instead of morphing between unrelated shots")
                if opts.sceneCuts {
                    HStack {
                        Text("Sensitivity").font(.footnote).opacity(0.6)
                        Slider(value: Binding(get: { 0.45 - opts.cutSensitivity }, set: { opts.cutSensitivity = 0.45 - $0 }), in: 0.05...0.40).tint(Theme.cyan)
                    }
                }
                toggle("Lock camera pans", $opts.panLock, "When the whole picture moves together, it is shifted as one rigid layer. Lines stay straight, clouds do not stretch.")
                toggle("Auto-detect held frames", $opts.autoDedupe, "Anime drawn on 2s/3s is de-duplicated automatically. This removes the stutter.")
                toggle("De-duplicate frames", $opts.dedupe, "Force it on even if no held frames are detected")
                toggle("Skip AI when speeding up", $opts.aiOnlyWhenSlow, "Fast parts use the nearest source frame. Raising the frame rate still uses AI.")
                toggle("Include audio", $opts.includeAudio, "Follows the edit: reversed, silent on freezes, pitch follows speed.")
                toggle("Motion blur", $opts.motionBlur, "Optical-flow blur: each pixel is smeared along its own motion, like Node Video's Motion Blur.")
                if opts.motionBlur {
                    HStack {
                        Text("Length \(Int(opts.shutterAngle))°").font(.footnote).opacity(0.6)
                        Slider(value: $opts.shutterAngle, in: 45...360, step: 15).tint(Theme.cyan)
                    }
                    label("Direction")
                    SegmentedChips(options: ExportOptions.BlurDirection.allCases.map { ($0.rawValue, $0) }, selection: $opts.blurDirection)
                    toggle("HD flow (slower)", $opts.blurHD, "More accurate motion vectors, fewer smeared edges.")
                }
                Button {
                    guard let url = player.url else { return }
                    Haptic.thud(); job.start(url: url, curve: curve, timeline: timeline, options: opts)
                } label: {
                    Text("Start export").font(.system(size: 17, weight: .bold, design: .rounded))
                        .frame(maxWidth: .infinity).padding(.vertical, 15).background(Theme.grad, in: Capsule())
                }.buttonStyle(PressStyle()).padding(.top, 6)
                if let e = job.errorText { Text(e).font(.footnote).foregroundColor(.red) }
            }
        }
    }

    var running: some View {
        VStack(alignment: .leading, spacing: 14) {
            ProgressView(value: job.progress).tint(Theme.cyan)
            Text(job.status).font(.footnote).opacity(0.7)
            Button { job.cancel() } label: {
                Text("Cancel").frame(maxWidth: .infinity).padding(.vertical, 13).background(Color.white.opacity(0.09), in: Capsule())
            }.buttonStyle(PressStyle())
        }
    }

    func done(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Finished").font(.headline)
            Text(job.summary).font(.footnote).opacity(0.6)
            ShareLink(item: url) {
                Text("Save or share video").font(.system(size: 17, weight: .bold, design: .rounded))
                    .frame(maxWidth: .infinity).padding(.vertical, 15).background(Theme.grad, in: Capsule())
            }
        }
    }

    var qualityNote: String {
        switch opts.quality {
        case .max: return "RIFE v4 runs at full size. Slowest, best flow."
        case .balanced: return "RIFE v4 runs at half size, then warps the full-size frames. About 3-4x faster, full detail kept."
        case .fast: return "RIFE v4 runs at quarter size, then warps full-size frames. Fastest. Anime uses one midpoint step."
        }
    }

    func label(_ s: String) -> some View { Text(s).font(.system(size: 13, weight: .semibold)).opacity(0.55) }

    func toggle(_ title: String, _ b: Binding<Bool>, _ sub: String) -> some View {
        Toggle(isOn: b) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .semibold))
                Text(sub).font(.system(size: 12)).opacity(0.5)
            }
        }.tint(Theme.cyan)
    }
}

/// Button-based segmented control. The system segmented Picker needed several presses to register inside the scroll view.
struct SegmentedChips<T: Hashable>: View {
    let options: [(String, T)]
    @Binding var selection: T

    var body: some View {
        HStack(spacing: 6) {
            ForEach(options.indices, id: \.self) { i in
                let option = options[i]
                Button {
                    if selection != option.1 { Haptic.tick() }
                    selection = option.1
                } label: {
                    Text(option.0)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundColor(.white)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(selection == option.1 ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.09)), in: Capsule())
                }
                .buttonStyle(PressStyle())
            }
        }
    }
}
