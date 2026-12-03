import SwiftUI

struct ExportSheet: View {
    @EnvironmentObject var curve: SpeedCurve
    @EnvironmentObject var player: PlayerModel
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
                Picker("", selection: $opts.mode) { ForEach(ExportOptions.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented)
                label("Output frame rate")
                Picker("", selection: $opts.outputFPS) {
                    Text("Source").tag(0.0); Text("30").tag(30.0); Text("60").tag(60.0); Text("120").tag(120.0)
                }.pickerStyle(.segmented)
                toggle("Scene-cut detection", $opts.sceneCuts, "Hard cuts hold a frame instead of morphing")
                if opts.sceneCuts {
                    HStack { Text("Sensitivity").font(.footnote).opacity(0.6); Slider(value: $opts.cutSensitivity, in: 0.05...0.4).tint(Theme.cyan) }
                }
                toggle("De-duplicate frames", $opts.dedupe, "For anime on 2s/3s: interpolate across unique frames")
                toggle("Skip AI when speeding up", $opts.aiOnlyWhenSlow, "Fast parts use the nearest source frame. Raising the frame rate still uses AI.")
                Text("Audio is not included in this version.").font(.footnote).opacity(0.5)
                Button {
                    guard let url = player.url else { return }
                    Haptic.thud(); job.start(url: url, curve: curve, options: opts)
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
