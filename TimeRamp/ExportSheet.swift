import SwiftUI
import UIKit

/// Export hub. Flowframes and Twixtor are two separate tools: each opens its own page with its own settings, its own live preview and
/// its own Export button. Both render the project's edit.
struct ExportSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackdrop()
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Export").font(.system(size: 22, weight: .bold)).foregroundColor(Color.primary)
                        Spacer()
                        Button("Close") { dismiss() }.foregroundColor(Theme.cyan)
                    }
                    NavigationLink {
                        FlowframesPage()
                    } label: {
                        hubCard("Flowframes", "AI frame interpolation. Boost 24 fps to 60 or 120, smooth slow-mo on top of your edit, clean line art.", "sparkles")
                    }.buttonStyle(PressStyle())
                    NavigationLink {
                        TwixtorPage()
                    } label: {
                        hubCard("Twixtor", "Speed ramps from your speed graph or Bezier curve, optical-flow synthesis, motion blur.", "speedometer")
                    }.buttonStyle(PressStyle())
                    Text("Both follow your project's edit. Each keeps its own settings and live preview.")
                        .font(.footnote).foregroundColor(.white.opacity(0.5))
                    Spacer()
                }
                .padding(16)
            }
            .toolbar(.hidden, for: .navigationBar)
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled(true)
    }

    private func hubCard(_ title: String, _ sub: String, _ icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 20, weight: .semibold)).foregroundColor(Color.primary)
                .frame(width: 44, height: 44)
                .background(Theme.grad, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 17, weight: .bold)).foregroundColor(Color.primary)
                Text(sub).font(.system(size: 12)).foregroundColor(.white.opacity(0.6)).multilineTextAlignment(.leading)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundColor(.white.opacity(0.4))
        }
        .padding(12)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

// MARK: shared pieces used by both pages

func exportLabel(_ s: String) -> some View {
    Text(s.uppercased()).font(.system(size: 11, weight: .bold)).foregroundColor(.white.opacity(0.5))
        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
}

func exportQualityNote(_ q: ExportOptions.Quality) -> String {
    switch q {
    case .max: return "RIFE v4 runs at full size. Slowest, cleanest. Optical flow uses a near full-size flow."
    case .balanced: return "RIFE v4 runs at half size, then warps full-size frames. Optical flow uses a 720 px flow."
    case .fast: return "RIFE v4 runs at quarter size. Fastest. Thin line art can wobble: use Balanced or Max for anime."
    }
}

struct ExportToggle: View {
    let title: String
    @Binding var isOn: Bool
    let sub: String

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundColor(Color.primary)
                Text(sub).font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
            }
        }
        .tint(Theme.cyan)
    }
}

/// Progress, cancel, and the finished file for one full export.
struct ExportRunView: View {
    @ObservedObject var job: ExportJob
    var onAgain: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if job.running {
                ProgressView(value: job.progress).tint(Theme.cyan)
                Text(job.status).font(.footnote).opacity(0.7)
                Button { job.cancel() } label: {
                    Text("Cancel").font(.system(size: 15, weight: .semibold)).frame(maxWidth: .infinity).padding(.vertical, 11)
                        .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }.buttonStyle(PressStyle())
            } else if let url = job.resultURL {
                Text("Finished").font(.system(size: 18, weight: .bold))
                if !job.badge.isEmpty {
                    Text(job.badge).font(.caption.bold()).padding(8).background(Theme.card, in: Capsule())
                }
                if !CutAudit.files.isEmpty { ShareLink("Share frames around cuts", items: CutAudit.files) }
                Text(job.summary).font(.footnote).opacity(0.6)
                ShareLink(item: url) {
                    Text("Save or share video").font(.system(size: 16, weight: .bold)).frame(maxWidth: .infinity).padding(.vertical, 12)
                        .background(Theme.grad, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                Button { onAgain() } label: {
                    Text("Change settings").font(.system(size: 14, weight: .semibold)).frame(maxWidth: .infinity).padding(.vertical, 10)
                        .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }.buttonStyle(PressStyle())
            } else if let message = job.errorText {
                Text("Export failed").font(.system(size: 18, weight: .bold))
                Text(message).font(.footnote).textSelection(.enabled)
                Button { job.errorText = nil; onAgain() } label: {
                    Text("Change settings").font(.system(size: 14, weight: .semibold)).frame(maxWidth: .infinity).padding(.vertical, 10)
                        .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }.buttonStyle(PressStyle())
            }
        }
        .foregroundColor(Color.primary)
    }
}

/// Tail and arc controls shared by both export pages.
struct TailControls: View {
    @ObservedObject var curve: SpeedCurve
    @Binding var opts: ExportOptions
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ExportToggle(title: "Warp guard", isOn: $opts.warpGuard, sub: "Replaces parts of an AI frame that match neither neighbouring frame (smears, speckle) with the nearer real frame.")
            ExportToggle(title: "Cut long holds", isOn: $opts.trimTail, sub: "If one picture stays on screen too long, the rest of it is cut so the clip keeps moving. Freezes you added are kept.")
            if opts.trimTail {
                HStack {
                    Text("Longest hold").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Text(String(format: "%.2fs", opts.maxHold)).font(.system(size: 13, weight: .semibold)).foregroundColor(Color.white.opacity(0.6))
                }
                Slider(value: $opts.maxHold, in: 0.05...1.0).tint(Theme.cyan)
            }
            HStack {
                Text("Even out curve").font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("\(Int(curve.arcBlend * 100))%").font(.system(size: 13, weight: .semibold)).foregroundColor(Color.white.opacity(0.6))
            }
            Slider(value: $curve.arcBlend, in: 0...0.8).tint(Theme.cyan)
            Text("Blends the ramp toward steady motion so a fast snap keeps travelling into the impact instead of creeping.")
                .font(.system(size: 12)).foregroundColor(Color.white.opacity(0.55))
        }
    }
}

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
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Color.primary)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(selection == option.1 ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.09)),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(PressStyle())
            }
        }
    }
}

/// System share sheet, opened automatically after "Just Export".
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// Opens the share sheet when an export that was started with "Just Export" finishes.
struct AutoShare: ViewModifier {
    @ObservedObject var job: ExportJob
    @Binding var armed: Bool
    @State private var url: URL?
    func body(content: Content) -> some View {
        content
            .onChange(of: job.resultURL) { u in if armed, let u { url = u; armed = false } }
            .sheet(isPresented: Binding(get: { url != nil }, set: { if !$0 { url = nil } })) {
                if let u = url { ShareSheet(items: [u]) }
            }
    }
}

/// Starts the export at once with the page's current settings.
struct JustExportButton: View {
    @ObservedObject var job: ExportJob
    @EnvironmentObject var player: PlayerModel
    @EnvironmentObject var curve: SpeedCurve
    @EnvironmentObject var timeline: Timeline
    let opts: ExportOptions
    @Binding var armed: Bool
    var body: some View {
        Button {
            guard let url = player.url else { return }
            Haptic.thud(); armed = true
            job.start(url: url, curve: curve, timeline: timeline, options: opts)
        } label: {
            Text("Just Export").font(.system(size: 16, weight: .bold)).foregroundColor(Color.primary)
                .frame(maxWidth: .infinity).padding(.vertical, 13)
                .background(player.hasVideo ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.09)), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(PressStyle()).disabled(!player.hasVideo)
    }
}
