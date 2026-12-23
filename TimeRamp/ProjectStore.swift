import SwiftUI
import AVFoundation

struct Project: Codable, Identifiable {
    var id = UUID()
    var name: String
    var tool: String          // "remap" or "parts"
    var date = Date()
}

private struct RemapState: Codable { var keys: [Keyframe]; var arcBlend: Double; var pieces: [Piece]; var video: String }

enum ProjectStore {
    private static var remapID: UUID?, remapSource: URL?
    static var root: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Projects") }
    static func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString) }

    static func all() -> [Project] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { d in
            (try? Data(contentsOf: d.appendingPathComponent("project.json"))).flatMap { try? JSONDecoder().decode(Project.self, from: $0) }
        }.sorted { $0.date > $1.date }
    }

    static func write(_ p: Project) throws {
        try FileManager.default.createDirectory(at: folder(p.id), withIntermediateDirectories: true)
        try JSONEncoder().encode(p).write(to: folder(p.id).appendingPathComponent("project.json"))
    }

    private static func touch(_ id: UUID, tool: String, name: String) throws {
        var p = all().first { $0.id == id } ?? Project(id: id, name: name, tool: tool)
        p.date = Date()
        try write(p)
    }

    @discardableResult
    static func saveRemap(_ player: PlayerModel, _ curve: SpeedCurve, _ timeline: Timeline) -> Bool {
        guard let source = player.url else { return false }
        if source != remapSource { remapID = UUID(); remapSource = source }
        guard let id = remapID else { return false }
        do {
            try touch(id, tool: "remap", name: "Remap \(Date().formatted(date: .abbreviated, time: .shortened))")
            let video = "video." + source.pathExtension, copy = folder(id).appendingPathComponent(video)
            if !FileManager.default.fileExists(atPath: copy.path) { try FileManager.default.copyItem(at: source, to: copy) }
            let state = RemapState(keys: curve.keys, arcBlend: curve.arcBlend, pieces: timeline.pieces, video: video)
            try JSONEncoder().encode(state).write(to: folder(id).appendingPathComponent("state.json"))
            let frames = AVAssetImageGenerator(asset: AVURLAsset(url: copy))
            frames.appliesPreferredTrackTransform = true
            frames.maximumSize = CGSize(width: 320, height: 320)
            if let cg = try? frames.copyCGImage(at: .zero, actualTime: nil) { try thumbnail(UIImage(cgImage: cg), id) }
            return true
        } catch { return false }
    }

    static func openRemap(_ id: UUID, _ player: PlayerModel, _ curve: SpeedCurve, _ timeline: Timeline) -> Bool {
        guard let data = try? Data(contentsOf: folder(id).appendingPathComponent("state.json")),
              let s = try? JSONDecoder().decode(RemapState.self, from: data) else { return false }
        let video = folder(id).appendingPathComponent(s.video)
        curve.keys = s.keys; curve.arcBlend = s.arcBlend; timeline.pieces = s.pieces
        remapID = id; remapSource = video
        player.load(video)
        return true
    }

    static func saveParts(_ id: UUID, source: UIImage, psd: URL, layers: [(String, URL)]) throws {
        let fm = FileManager.default
        try touch(id, tool: "parts", name: "Parts \(Date().formatted(date: .abbreviated, time: .shortened))")
        let dir = folder(id)
        try source.pngData()?.write(to: dir.appendingPathComponent("source.png"))
        var files = [(psd, "layers.psd")]
        for (i, layer) in layers.enumerated() { files.append((layer.1, String(format: "%02d-%@.png", i, layer.0))) }
        for (from, name) in files {
            let to = dir.appendingPathComponent(name)
            if from.path == to.path { continue }
            try? fm.removeItem(at: to)
            try fm.copyItem(at: from, to: to)
        }
        try thumbnail(source, id)
    }

    private static func thumbnail(_ image: UIImage, _ id: UUID) throws {
        let k = 320 / max(image.size.width, image.size.height, 1)
        let size = CGSize(width: image.size.width * k, height: image.size.height * k)
        let small = UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        try small.jpegData(compressionQuality: 0.8)?.write(to: folder(id).appendingPathComponent("thumb.jpg"))
    }

    static func duplicate(_ p: Project) {
        var copy = p; copy.id = UUID(); copy.name += " copy"; copy.date = Date()
        do { try FileManager.default.copyItem(at: folder(p.id), to: folder(copy.id)); try write(copy) } catch {}
    }

    static func delete(_ p: Project) {
        try? FileManager.default.removeItem(at: folder(p.id))
        if remapID == p.id { remapID = nil; remapSource = nil }
    }
}

struct ProjectShelf: View {
    let projects: [Project]
    let open: (Project) -> Void
    let changed: () -> Void
    @State private var renaming: Project?
    @State private var asking = false
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Projects").font(.system(size: 21, weight: .bold))
            if projects.isEmpty { Text("Saved work appears here.").font(.footnote).foregroundColor(.gray) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105))]) {
                ForEach(projects) { p in
                    Button { open(p) } label: {
                        VStack {
                            Image(uiImage: UIImage(contentsOfFile: ProjectStore.folder(p.id).appendingPathComponent("thumb.jpg").path) ?? UIImage())
                                .resizable().scaledToFit().frame(height: 100)
                            Text(p.name).font(.caption).lineLimit(2)
                        }.padding(6).frame(maxWidth: .infinity).background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
                    }
                    .contextMenu {
                        Button("Open") { open(p) }
                        Button("Rename") { name = p.name; renaming = p; asking = true }
                        Button("Duplicate") { ProjectStore.duplicate(p); changed() }
                        if p.tool == "parts" { ShareLink("Re-export PSD", item: ProjectStore.folder(p.id).appendingPathComponent("layers.psd")) }
                        Button("Delete", role: .destructive) { ProjectStore.delete(p); changed() }
                    }
                }
            }
        }
        .padding(.horizontal, 12).foregroundColor(Color.primary)
        .alert("Rename project", isPresented: $asking) {
            TextField("Name", text: $name)
            Button("Save") { if var p = renaming { p.name = name; try? ProjectStore.write(p); changed() } }
            Button("Cancel", role: .cancel) {}
        }
    }
}
