import SwiftUI
import PhotosUI
import CoreML
import Vision
import CoreImage

private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

// MARK: - Model download (runs once, then everything is offline)
private enum ModelStore {
    static let sizeText = "about 0.23 GB"
    static let models = [("Parts", "VioletXF/manga-character-parts-coreml"), ("LaMa", "singletonstudio/LaMa-CoreML")]
    static var dir: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("PartsModels") }
    static func compiled(_ n: String) -> URL { dir.appendingPathComponent("\(n).mlmodelc") }
    static var installed: Bool { models.allSatisfy { FileManager.default.fileExists(atPath: compiled($0.0).path) } }

    static func install(status: @MainActor (String) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, repo) in models where !fm.fileExists(atPath: compiled(name).path) {
            let pack = fm.temporaryDirectory.appendingPathComponent("\(name).mlpackage")
            try? fm.removeItem(at: pack)
            for file in ["Manifest.json", "Data/com.apple.CoreML/model.mlmodel", "Data/com.apple.CoreML/weights/weight.bin"] {
                await status("Downloading \(name): \((file as NSString).lastPathComponent)")
                guard let url = URL(string: "https://huggingface.co/\(repo)/resolve/main/\(name).mlpackage/\(file)") else { throw Failure("Bad link") }
                let (tmp, resp) = try await URLSession.shared.download(from: url)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("Download failed: \(name)") }
                let out = pack.appendingPathComponent(file)
                try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: tmp, to: out)
            }
            await status("Preparing \(name) for this iPhone…")
            let built = try await MLModel.compileModel(at: pack)
            try fm.moveItem(at: built, to: compiled(name))
            try? fm.removeItem(at: pack)
        }
    }
}

// MARK: - Split and redraw
private struct PartLayer: Identifiable {
    let id = UUID()
    let name: String, image: UIImage, url: URL
}

private func makeImage(_ px: [UInt8], _ w: Int, _ h: Int, gray: Bool = false) throws -> CGImage {
    let n = gray ? 1 : 4
    guard let p = CGDataProvider(data: Data(px) as CFData),
          let c = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8 * n, bytesPerRow: w * n,
                          space: gray ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGBitmapInfo(rawValue: (gray ? CGImageAlphaInfo.none : .last).rawValue),
                          provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { throw Failure("Image error") }
    return c
}

private struct Splitter {
    let w: Int, h: Int
    var px: [UInt8]              // RGBA; alpha 0 = background
    var part: [Int] = []         // per pixel, -1 = background
    static let names = ["Body and clothes", "Neck", "Ears", "Face", "Nose", "Mouth", "Eyes", "Brows", "Glasses", "Hair", "Hat"]
    // model class (19 face-parsing classes) -> part, listed back to front
    static let map = [0, 3, 7, 7, 6, 6, 8, 2, 2, 2, 4, 5, 5, 5, 1, 0, 0, 9, 10]

    init(_ image: UIImage) throws {
        let sw = image.size.width * image.scale, sh = image.size.height * image.scale
        let k = min(1, 1536 / max(sw, sh))
        let width = max(1, Int(sw * k)), height = max(1, Int(sh * k))
        var data = [UInt8](repeating: 255, count: width * height * 4)
        let f = UIGraphicsImageRendererFormat(); f.scale = 1
        let size = CGSize(width: width, height: height)
        let flat = UIGraphicsImageRenderer(size: size, format: f).image { c in
            UIColor.white.setFill(); c.fill(CGRect(origin: .zero, size: size)); image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let cg = flat.cgImage else { throw Failure("Could not read the image") }
        data.withUnsafeMutableBytes { b in
            CGContext(data: b.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
                .draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        w = width; h = height; px = data
        if #available(iOS 17.0, *) { try cutBackground(cg) } else { throw Failure("Parts Studio needs iOS 17 or later") }
    }

    @available(iOS 17.0, *)
    mutating func cutBackground(_ cg: CGImage) throws {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cg)
        try handler.perform([request])
        guard let r = request.results?.first else { return }   // nothing found: keep everything
        let mask = try r.generateScaledMaskForImage(forInstances: r.allInstances, from: handler)
        guard CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent32Float,
              CVPixelBufferGetWidth(mask) == w, CVPixelBufferGetHeight(mask) == h else { return }
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else { return }
        for y in 0..<h {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(mask)).assumingMemoryBound(to: Float.self)
            for x in 0..<w where row[x] < 0.5 { px[(y * w + x) * 4 + 3] = 0 }
        }
    }

    func parse(_ model: MLModel, x0: Int, y0: Int, side: Int) throws -> [Int] {
        guard let key = model.modelDescription.inputDescriptionsByName.keys.first else { throw Failure("Bad parts model") }
        let input = try MLMultiArray(shape: [1, 3, 512, 512], dataType: .float32)
        let ptr = input.dataPointer.assumingMemoryBound(to: Float32.self)
        let mean: [Float] = [0.485, 0.456, 0.406], std: [Float] = [0.229, 0.224, 0.225]
        for j in 0..<512 {
            for i in 0..<512 {
                let x = x0 + i * side / 512, y = y0 + j * side / 512
                let inside = x >= 0 && y >= 0 && x < w && y < h && px[(y * w + x) * 4 + 3] > 0
                for c in 0..<3 {
                    let v: Float = inside ? Float(px[(y * w + x) * 4 + c]) / 255 : 1
                    ptr[c * 262144 + j * 512 + i] = (v - mean[c]) / std[c]
                }
            }
        }
        let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [key: input]))
        guard let name = out.featureNames.first, let a = out.featureValue(for: name)?.multiArrayValue, a.count == 262144 else { throw Failure("Unexpected model output") }
        return (0..<262144).map { a[$0].intValue }
    }

    func box(_ ids: [Int]) -> (Int, Int, Int, Int)? {
        var x0 = w, y0 = h, x1 = -1, y1 = -1
        for p in 0..<(w * h) where ids.contains(part[p]) {
            x0 = min(x0, p % w); x1 = max(x1, p % w); y0 = min(y0, p / w); y1 = max(y1, p / w)
        }
        return x1 < 0 ? nil : (x0, y0, x1, y1)
    }

    /// First pass over the whole picture finds the head, second pass reads it closely.
    mutating func split(_ model: MLModel) throws {
        var side = max(w, h), x0 = (w - side) / 2, y0 = (h - side) / 2
        let first = try parse(model, x0: x0, y0: y0, side: side)
        var a = (512, 512, -1, -1)
        for i in 0..<262144 where (1...13).contains(first[i]) {
            a = (min(a.0, i % 512), min(a.1, i / 512), max(a.2, i % 512), max(a.3, i / 512))
        }
        guard a.2 >= 0 else { throw Failure("No face found. Use a front-facing character, cropped near the head.") }
        let cx = x0 + (a.0 + a.2) * side / 1024, cy = y0 + (a.1 + a.3) * side / 1024
        side = max(64, max(a.2 - a.0, a.3 - a.1) * side * 22 / 5120)
        x0 = cx - side / 2; y0 = cy - side / 2
        let close = try parse(model, x0: x0, y0: y0, side: side)
        part = [Int](repeating: -1, count: w * h)
        for p in 0..<(w * h) where px[p * 4 + 3] > 0 {
            let x = p % w - x0, y = p / w - y0
            var cls = 0
            if x >= 0 && y >= 0 && x < side && y < side { cls = close[(y * 512 / side) * 512 + x * 512 / side] }
            part[p] = Splitter.map[min(18, max(0, cls))]
        }
    }

    /// Area of a lower part that is hidden behind the parts above it.
    func hidden(_ id: Int) -> [Bool] {
        var hole = [Bool](repeating: false, count: w * h)
        guard let b = box([id]) else { return hole }
        if id == 0 {
            var front = (0..<(w * h)).filter { part[$0] == 0 }
            for _ in 0..<(w / 20) {
                var next: [Int] = []
                for p in front {
                    for n in [p - 1, p + 1, p - w, p + w] where n >= 0 && n < w * h && part[n] > 0 && !hole[n] { hole[n] = true; next.append(n) }
                }
                front = next
            }
            return hole
        }
        // Face and neck: complete the head / neck shape upwards as an ellipse
        let bw = Double(b.2 - b.0), bh = Double(b.3 - b.1)
        let top = Double(b.1) - bh * (id == 3 ? 0.45 : 0.6)
        let cx = Double(b.0 + b.2) / 2, cy = (top + Double(b.3)) / 2
        let rx = max(1, bw / 2), ry = max(1, (Double(b.3) - top) / 2)
        for p in 0..<(w * h) where part[p] > id {
            let dx = (Double(p % w) - cx) / rx, dy = (Double(p / w) - cy) / ry
            hole[p] = dx * dx + dy * dy <= 1
        }
        return hole
    }

    /// LaMa repaints the hidden area, seeing only this part's own colours.
    func redraw(_ layer: inout [UInt8], id: Int, hole: [Bool], lama: MLModel) throws {
        var x0 = w, y0 = h, x1 = 0, y1 = 0, sum = [0, 0, 0], count = 0
        for p in 0..<(w * h) where part[p] == id || hole[p] {
            x0 = min(x0, p % w); x1 = max(x1, p % w); y0 = min(y0, p / w); y1 = max(y1, p / w)
            if part[p] == id { for c in 0..<3 { sum[c] += Int(px[p * 4 + c]) }; count += 1 }
        }
        guard count > 0, hole.contains(true) else { return }
        let side = max(x1 - x0, y1 - y0) * 11 / 10 + 8
        let ox = (x0 + x1 - side) / 2, oy = (y0 + y1 - side) / 2
        var img = [UInt8](repeating: 255, count: 800 * 800 * 4), mask = [UInt8](repeating: 0, count: 800 * 800)
        for j in 0..<800 {
            for i in 0..<800 {
                let x = ox + i * side / 800, y = oy + j * side / 800, q = j * 800 + i
                let p = x >= 0 && y >= 0 && x < w && y < h ? y * w + x : -1
                for c in 0..<3 { img[q * 4 + c] = p >= 0 && part[p] == id ? px[p * 4 + c] : UInt8(sum[c] / count) }
                if p >= 0 && hole[p] { mask[q] = 255 }
            }
        }
        let inputs = lama.modelDescription.inputDescriptionsByName
        guard let ic = inputs["image"]?.imageConstraint, let mc = inputs["mask"]?.imageConstraint else { throw Failure("Unexpected inpaint model") }
        let feed = try MLDictionaryFeatureProvider(dictionary: [
            "image": MLFeatureValue(cgImage: try makeImage(img, 800, 800), constraint: ic, options: nil),
            "mask": MLFeatureValue(cgImage: try makeImage(mask, 800, 800, gray: true), constraint: mc, options: nil)])
        guard let buffer = try lama.prediction(from: feed).featureValue(for: "output")?.imageBufferValue else { throw Failure("Inpaint model gave no image") }
        var out = [UInt8](repeating: 0, count: 800 * 800 * 4)
        CIContext().render(CIImage(cvPixelBuffer: buffer), toBitmap: &out, rowBytes: 3200,
                           bounds: CGRect(x: 0, y: 0, width: 800, height: 800), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        for p in 0..<(w * h) where hole[p] {
            let i = min(799, max(0, (p % w - ox) * 800 / side)), j = min(799, max(0, (p / w - oy) * 800 / side))
            for c in 0..<3 { layer[p * 4 + c] = out[(j * 800 + i) * 4 + c] }
            layer[p * 4 + 3] = 255
        }
    }

    func run() throws -> (URL, [PartLayer]) {
        var copy = self
        let config = MLModelConfiguration(); config.computeUnits = .cpuAndGPU
        try copy.split(try MLModel(contentsOf: ModelStore.compiled("Parts"), configuration: config))
        let lama = try MLModel(contentsOf: ModelStore.compiled("LaMa"), configuration: config)
        var parts: [PartLayer] = [], records = Data(), planes = Data()
        let tmp = FileManager.default.temporaryDirectory
        for id in 0..<Splitter.names.count {
            var layer = [UInt8](repeating: 0, count: w * h * 4), count = 0
            for p in 0..<(w * h) where copy.part[p] == id {
                for c in 0..<4 { layer[p * 4 + c] = copy.px[p * 4 + c] }
                count += 1
            }
            if count < 20 { continue }
            if [0, 1, 3].contains(id) { try copy.redraw(&layer, id: id, hole: copy.hidden(id), lama: lama) }
            let name = Splitter.names[id]
            let image = UIImage(cgImage: try makeImage(layer, w, h))
            let url = tmp.appendingPathComponent("\(name).png")
            try image.pngData()?.write(to: url)
            parts.append(PartLayer(name: name, image: image, url: url))
            // PSD layer record (full canvas, uncompressed)
            for v in [0, 0, h, w] { records.be32(v) }
            records.be16(4)
            for ch in [-1, 0, 1, 2] { records.be16(ch); records.be32(w * h + 2) }
            records.append(contentsOf: Array("8BIMnorm".utf8)); records.append(contentsOf: [255, 0, 0, 0])
            var label = [UInt8(name.utf8.count)] + Array(name.utf8)
            while label.count % 4 != 0 { label.append(0) }
            records.be32(8 + label.count); records.be32(0); records.be32(0); records.append(contentsOf: label)
            for c in [3, 0, 1, 2] { planes.be16(0); planes.append(contentsOf: stride(from: c, to: layer.count, by: 4).map { layer[$0] }) }
        }
        var info = Data()
        info.be16(-parts.count); info.append(records); info.append(planes)
        if info.count % 2 != 0 { info.append(0) }
        var d = Data("8BPS".utf8)
        d.be16(1); d.append(Data(count: 6)); d.be16(4); d.be32(h); d.be32(w); d.be16(8); d.be16(3)
        d.be32(0); d.be32(0)
        d.be32(info.count + 8); d.be32(info.count); d.append(info); d.be32(0); d.be16(0)
        for c in 0..<4 { d.append(contentsOf: stride(from: c, to: px.count, by: 4).map { px[$0] }) }
        let psd = tmp.appendingPathComponent("character-layers.psd")
        try d.write(to: psd)
        return (psd, parts)
    }
}

private extension Data {
    mutating func be16(_ v: Int) { append(UInt8((v >> 8) & 255)); append(UInt8(v & 255)) }
    mutating func be32(_ v: Int) { be16(v >> 16); be16(v) }
}

// MARK: - Screen
struct PartsStudioView: View {
    let onClose: () -> Void
    @State private var ready = ModelStore.installed
    @State private var ask = false
    @State private var pick: PhotosPickerItem?
    @State private var source: UIImage?
    @State private var parts: [PartLayer] = []
    @State private var psd: URL?
    @State private var status = ""
    @State private var busy = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 12) {
                    HStack {
                        Button(action: onClose) { Image(systemName: "chevron.left") }.disabled(busy)
                        Text("PARTS STUDIO").font(.system(size: 17, weight: .heavy)).tracking(1.5)
                        Spacer()
                        if ready { PhotosPicker("Choose image", selection: $pick, matching: .images).disabled(busy) }
                    }
                    if !ready {
                        Button("Download models") { ask = true }.buttonStyle(.borderedProminent).disabled(busy)
                    } else {
                        if let s = source { Image(uiImage: s).resizable().scaledToFit().frame(maxHeight: 280) }
                        Button("Make Layers", action: make).buttonStyle(.borderedProminent).disabled(source == nil || busy)
                    }
                    if busy { ProgressView() }
                    if !status.isEmpty { Text(status).font(.footnote).multilineTextAlignment(.center) }
                    if let f = psd { ShareLink("Share layered PSD", item: f).buttonStyle(.bordered) }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 105))]) {
                        ForEach(parts) { p in
                            ShareLink(item: p.url) {
                                VStack {
                                    Image(uiImage: p.image).resizable().scaledToFit().frame(height: 120)
                                    Text(p.name).font(.caption).lineLimit(1)
                                }
                                .padding(6).frame(maxWidth: .infinity)
                                .background(Color(white: 0.22), in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                }
                .padding(14)
            }
        }
        .foregroundColor(.white).tint(.cyan)
        .onAppear { if !ready { ask = true } }
        .alert("Download Parts Studio?", isPresented: $ask) {
            Button("Proceed", action: download)
            Button("Cancel", role: .cancel, action: onClose)
        } message: {
            Text("This part is going to be \(ModelStore.sizeText). Would you like to proceed?")
        }
        .onChange(of: pick) { item in
            Task { @MainActor in
                guard let d = try? await item?.loadTransferable(type: Data.self), let i = UIImage(data: d) else { return }
                source = i; parts = []; psd = nil; status = ""
            }
        }
    }

    func download() {
        busy = true
        UIApplication.shared.isIdleTimerDisabled = true
        Task { @MainActor in
            do { try await ModelStore.install { status = $0 }; ready = true; status = "Ready. Works offline now." }
            catch { status = error.localizedDescription }
            busy = false; UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    func make() {
        guard let img = source else { return }
        busy = true; parts = []; psd = nil; status = "Splitting and redrawing on your iPhone…"
        Task { @MainActor in
            do {
                let (file, layers) = try await Task.detached(priority: .userInitiated) { try Splitter(img).run() }.value
                psd = file; parts = layers; status = "\(layers.count) parts. Tap one to share it."
            } catch { status = error.localizedDescription }
            busy = false
        }
    }
}
