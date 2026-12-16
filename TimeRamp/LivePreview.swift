import AVKit
import Combine
import SwiftUI

/// Live preview. It renders a short, downscaled window of the REAL export around the playhead: the same ExportJob, the same time map
/// (SpeedCurveMapper), the same frame planning, the same RIFE / optical-flow / blur code, only smaller and shorter. That is why timing and
/// motion match the final export 1:1. It runs on the export's background thread, so the UI never blocks; changing any setting cancels
/// the running preview and starts a new one after a short pause, and the finished clip loops.
final class LivePreviewModel: ObservableObject {
    @Published var player: AVPlayer?
    @Published var rendering = false
    @Published var progress = 0.0
    @Published var note = "Preview not rendered yet"

    private var job: ExportJob?
    private var bag = Set<AnyCancellable>()
    private var pending: DispatchWorkItem?
    private var currentFile: URL?
    private var loopToken: NSObjectProtocol?

    func request(url: URL, curve: SpeedCurve, timeline: Timeline, options: ExportOptions, center: Double, delay: Double = 0.8) {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.start(url: url, curve: curve, timeline: timeline, options: options, center: center)
        }
        pending = item
        rendering = true
        note = "Updating preview…"
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func start(url: URL, curve: SpeedCurve, timeline: Timeline, options: ExportOptions, center: Double) {
        job?.cancel()
        bag.removeAll()
        var o = options
        o.previewCenter = min(max(center, 0), 1)
        o.previewSeconds = 2.0
        o.previewMaxSide = 540
        o.includeAudio = false
        let j = ExportJob()
        job = j
        progress = 0
        rendering = true
        j.$progress.receive(on: DispatchQueue.main).sink { [weak self] p in self?.progress = p }.store(in: &bag)
        j.$resultURL.compactMap { $0 }.receive(on: DispatchQueue.main).sink { [weak self] u in self?.play(u) }.store(in: &bag)
        j.$errorText.compactMap { $0 }.receive(on: DispatchQueue.main).sink { [weak self] e in
            self?.rendering = false
            self?.note = e
        }.store(in: &bag)
        j.start(url: url, curve: curve, timeline: timeline, options: o, qos: .utility)
    }

    private func play(_ u: URL) {
        let old = currentFile
        currentFile = u
        let item = AVPlayerItem(url: u)
        let p = AVPlayer(playerItem: item)
        p.isMuted = true
        if let t = loopToken { NotificationCenter.default.removeObserver(t) }
        loopToken = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak p] _ in
            p?.seek(to: .zero)
            p?.play()
        }
        player = p
        p.play()
        rendering = false
        note = ""
        if let o = old, o != u { try? FileManager.default.removeItem(at: o) }
    }

    func stop() {
        pending?.cancel()
        job?.cancel()
        bag.removeAll()
        player?.pause()
        if let t = loopToken { NotificationCenter.default.removeObserver(t); loopToken = nil }
        if let f = currentFile { try? FileManager.default.removeItem(at: f); currentFile = nil }
    }
}

struct LivePreviewView: View {
    let url: URL?
    @ObservedObject var curve: SpeedCurve
    @ObservedObject var timeline: Timeline
    let options: ExportOptions
    @Binding var center: Double
    @StateObject private var model = LivePreviewModel()

    var body: some View {
        VStack(spacing: 6) {
            screen
            HStack(spacing: 8) {
                Text("Preview at").font(.system(size: 11, weight: .semibold)).foregroundColor(.white.opacity(0.6))
                Slider(value: $center, in: 0...1, onEditingChanged: { editing in if !editing { refresh(0.2) } }).tint(Theme.cyan)
                Button { refresh(0) } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .bold)).foregroundColor(.white)
                        .frame(width: 34, height: 28)
                        .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }.buttonStyle(PressStyle())
            }
        }
        .onAppear { refresh(0.3) }
        .onChange(of: options) { _ in refresh(0.8) }
        .onChange(of: timeline.pieces) { _ in refresh(0.8) }
        .onChange(of: curve.keys) { _ in refresh(0.8) }
        .onDisappear { model.stop() }
    }

    private var screen: some View {
        ZStack {
            Color.black
            if let p = model.player { VideoPlayer(player: p) }
            overlay
        }
        .frame(height: 210)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    @ViewBuilder private var overlay: some View {
        if model.rendering {
            VStack(spacing: 6) {
                Spacer()
                ProgressView(value: model.progress).tint(Theme.cyan).padding(.horizontal, 24)
                Text("Rendering preview (2 s, downscaled, same engine as export)")
                    .font(.system(size: 10, weight: .semibold)).foregroundColor(.white.opacity(0.8))
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .padding(.bottom, 8)
            }
        } else if !model.note.isEmpty {
            Text(model.note).font(.system(size: 12)).foregroundColor(.white.opacity(0.6)).padding()
        }
    }

    private func refresh(_ delay: Double) {
        guard let u = url else { model.note = "Import a clip first"; return }
        model.request(url: u, curve: curve, timeline: timeline, options: options, center: center, delay: delay)
    }
}
