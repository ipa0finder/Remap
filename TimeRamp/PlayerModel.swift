import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct Movie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { m in SentTransferredFile(m.url) } importing: { r in
            let dst = FileManager.default.temporaryDirectory.appendingPathComponent(r.file.lastPathComponent)
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.copyItem(at: r.file, to: dst)
            return Movie(url: dst)
        }
    }
}

/// Phase 1 preview: live-ramps AVPlayer.rate from the speed curve. Frame-accurate export comes in Phase 2.
final class PlayerModel: ObservableObject {
    let player = AVPlayer()
    @Published var duration: Double = 0
    @Published var progress: Double = 0
    @Published var playing = false
    @Published var hasVideo = false
    var curve: SpeedCurve?
    private(set) var url: URL?
    private var timer: Timer?

    init() {
        player.isMuted = true
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in self?.tick() }
    }

    func load(_ url: URL) {
        self.url = url
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        let asset = item.asset
        Task {
            let d = try? await asset.load(.duration)
            await MainActor.run {
                self.duration = d?.seconds ?? 0
                self.progress = 0
                self.playing = false
                self.hasVideo = true
            }
        }
    }

    func seek(_ p: Double) {
        progress = p
        player.seek(to: CMTime(seconds: p * duration, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func toggle() {
        guard hasVideo else { return }
        if playing { pause() } else {
            if progress >= 0.999 { seek(0) }
            playing = true
            player.rate = Float(curve?.speed(at: progress) ?? 1)
        }
    }

    func pause() { playing = false; player.pause() }

    private func tick() {
        guard duration > 0 else { return }
        progress = min(max(player.currentTime().seconds / duration, 0), 1)
        guard playing else { return }
        if progress >= 0.999 { pause(); return }
        player.rate = Float(curve?.speed(at: progress) ?? 1)
    }
}

final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct PlayerView: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        v.backgroundColor = .black
        return v
    }
    func updateUIView(_ uiView: PlayerUIView, context: Context) {}
}
