import SwiftUI
import PhotosUI
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

enum Backgrounds {
    static let videos = ["mp4", "mov", "m4v"], images = ["gif", "png", "jpg", "jpeg", "heic"]
    static var dir: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Backgrounds") }

    /// Copies a media file in, or takes the first usable one out of a zip / .tendies. Returns the stored setting.
    static func install(_ url: URL) throws -> String {
        let fm = FileManager.default
        var media = url
        var temp: URL?
        defer { if let t = temp { try? fm.removeItem(at: t) } }
        if ["zip", "tendies"].contains(url.pathExtension.lowercased()) {
            let out = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            temp = out
            try unzip(url, to: out)
            let files = (fm.enumerator(at: out, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }) ?? []
            let pictures = files.filter { images.contains($0.pathExtension.lowercased()) }
            let frames = Dictionary(grouping: pictures) { $0.deletingLastPathComponent() }.values.max { $0.count < $1.count } ?? []
            let moving = (videos + ["gif"]).compactMap({ ext in files.first { $0.pathExtension.lowercased() == ext } }).first
            if moving == nil && frames.count >= 8 {        // .ca wallpapers often ship numbered frames
                let name = "bg-\(UUID().uuidString).frames"
                try? fm.removeItem(at: dir)
                let folder = dir.appendingPathComponent(name)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                for f in frames { try fm.copyItem(at: f, to: folder.appendingPathComponent(f.lastPathComponent)) }
                return "file:" + name
            }
            func bytes(_ u: URL) -> Int { (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
            guard let best = moving ?? pictures.max(by: { bytes($0) < bytes($1) }) else {
                throw CocoaError(.fileReadUnsupportedScheme, userInfo: [NSLocalizedDescriptionKey: "No video or picture in that pack"])
            }
            media = best
        }
        let ext = media.pathExtension.lowercased()
        guard (videos + images).contains(ext) else {
            throw CocoaError(.fileReadUnsupportedScheme, userInfo: [NSLocalizedDescriptionKey: "iOS can't play .\(ext) files"])
        }
        try? fm.removeItem(at: dir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = "bg-\(UUID().uuidString).\(ext)"
        try fm.copyItem(at: media, to: dir.appendingPathComponent(name))
        return "file:" + name
    }
}

struct AppBackdrop: View {
    @AppStorage("bg") private var bg = "black"
    @AppStorage("bgDim") private var dim = 0.45
    @AppStorage("bgBlur") private var blur = 0.0
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let base: Color = scheme == .dark ? .black : Color(white: 0.95)
        ZStack {
            base
            if bg == "aurora" {
                TimelineView(.animation(minimumInterval: 1 / 20)) { t in
                    let a = t.date.timeIntervalSinceReferenceDate / 6
                    ZStack {
                        Circle().fill(Theme.cyan).offset(x: 130 * cos(a), y: 220 * sin(a))
                        Circle().fill(Color.gray).offset(x: -130 * cos(a * 0.7), y: -220 * sin(a * 0.7))
                    }.blur(radius: 90)
                }
            } else if bg.hasPrefix("file:") {
                let url = Backgrounds.dir.appendingPathComponent(String(bg.dropFirst(5)))
                GeometryReader { g in
                    MediaView(url: url).frame(width: g.size.width, height: g.size.height).clipped()
                }.id(bg).blur(radius: blur)
            }
            if bg != "black" { base.opacity(dim) }
        }
        .ignoresSafeArea().allowsHitTesting(false)
    }
}

private final class BackdropPlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var looper: AVPlayerLooper?
}

private struct MediaView: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> UIView {
        if Backgrounds.videos.contains(url.pathExtension) {
            let view = BackdropPlayerView(), player = AVQueuePlayer()
            player.isMuted = true
            player.preventsDisplaySleepDuringVideoPlayback = false
            view.looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
            let layer = view.layer as! AVPlayerLayer
            layer.player = player; layer.videoGravity = .resizeAspectFill
            player.play()
            return view
        }
        let view = UIImageView()
        view.contentMode = .scaleAspectFill; view.clipsToBounds = true
        if url.pathExtension == "frames" {
            let all = ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [])
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            let step = max(1, (all.count + 89) / 90)
            let frames = stride(from: 0, to: all.count, by: step).compactMap {
                CGImageSourceCreateWithURL(all[$0] as CFURL, nil).flatMap { src in
                    CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 960] as CFDictionary)
                }.map { UIImage(cgImage: $0) }
            }
            view.image = UIImage.animatedImage(with: frames, duration: Double(all.count) / 30)
        } else if url.pathExtension == "gif", let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let count = min(CGImageSourceGetCount(src), 90)
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 720] as CFDictionary
            let frames = (0..<count).compactMap { CGImageSourceCreateThumbnailAtIndex(src, $0, options).map { UIImage(cgImage: $0) } }
            view.image = UIImage.animatedImage(with: frames, duration: Double(count) / 12)
        } else {
            view.image = UIImage(contentsOfFile: url.path)
        }
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { (view.layer as? AVPlayerLayer)?.player?.play() }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? { proposal.replacingUnspecifiedDimensions() }
}

struct BackgroundSheet: View {
    @AppStorage("bg") private var bg = "black"
    @AppStorage("bgDim") private var dim = 0.45
    @AppStorage("bgBlur") private var blur = 0.0
    @State private var pick: PhotosPickerItem?
    @State private var files = false
    @State private var message = ""

    var body: some View {
        ZStack {
            AppBackdrop()
            VStack(spacing: 16) {
                Text("Background").font(.headline)
                HStack {
                    Button("OLED black") { bg = "black" }
                    Button("Aurora") { bg = "aurora" }
                }
                PhotosPicker("Video or picture from Photos", selection: $pick, matching: .any(of: [.videos, .images]))
                Button("Video, GIF, zip or .tendies from Files") { files = true }
                Text("Dim"); Slider(value: $dim, in: 0...0.85)
                Text("Blur"); Slider(value: $blur, in: 0...30)
                Text(message).font(.footnote)
            }
            .buttonStyle(.bordered).padding(20)
        }
        .presentationDetents([.medium, .large])
        .fileImporter(isPresented: $files, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            use(url)
        }
        .onChange(of: pick) { item in
            Task { @MainActor in
                guard let item, let data = try? await item.loadTransferable(type: Data.self) else { return }
                let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "mov"
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("picked.\(ext)")
                try? data.write(to: tmp)
                use(tmp)
            }
        }
    }

    private func use(_ url: URL) {
        do { bg = try Backgrounds.install(url); message = "" } catch { message = error.localizedDescription }
    }
}
