import SwiftUI
import UIKit

/// Shown after a clip is loaded: go straight to Time Remap, or interpolate the clip first (Flowframe & Twixtor).
struct WorkflowChoiceView: View {
    var onRemap: () -> Void
    var onFlow: () -> Void
    var onClose: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.94).ignoresSafeArea().onTapGesture { onClose() }
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("What do you want to do?").font(.system(size: 20, weight: .bold))
                    Spacer()
                    Button { Haptic.tap(); onClose() } label: {
                        Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).frame(width: 36, height: 36)
                    }.buttonStyle(PressStyle())
                }
                card("Time Remap", "Curve and speed graph, split, reverse, freeze. Export from the editor afterwards.", "timer", filled: true, action: onRemap)
                card("Flowframe & Twixtor", "Interpolate the clip first with cut and flash protection, then export it or open it in Time Remap.", "sparkles", filled: false, action: onFlow)
            }
            .padding(16)
        }
        .foregroundColor(.white)
    }

    private func card(_ title: String, _ text: String, _ icon: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button { Haptic.tap(); action() } label: {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.system(size: 24, weight: .semibold)).frame(width: 40)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 17, weight: .bold))
                    Text(text).font(.system(size: 12)).opacity(0.75).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(16).frame(maxWidth: .infinity, minHeight: 96, alignment: .leading)
            .background(filled ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.white.opacity(0.09)),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }.buttonStyle(PressStyle())
    }
}

/// System share sheet, opened automatically after "Just Export".
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
