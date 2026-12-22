import SwiftUI
import PhotosUI
import Vision
import CoreImage

enum PartGroup: Int, CaseIterable {   // raw value = stacking order, back to front
    case unsorted, body, clothes, face, mouth, eyes, hair
    var name: String { ["Unsorted", "Body", "Clothes", "Face", "Mouth", "Eyes", "Hair"][rawValue] }
    var rgb: (Int, Int, Int) { [(0,0,0), (255,160,0), (0,120,255), (255,220,0), (255,0,80), (0,220,120), (190,0,255)][rawValue] }
}

private func neighbours(_ p: Int, _ w: Int, _ h: Int, _ body: (Int) -> Void) {
    let x = p % w
    if x > 0 { body(p - 1) }
    if x < w - 1 { body(p + 1) }
    if p >= w { body(p - w) }
    if p < w * (h - 1) { body(p + w) }
}

struct PartsBitmap {
    let w: Int, h: Int
    var px: [UInt8]                    // RGBA, straight alpha
    var labels: [Int32] = []
    var mean: [(Int, Int, Int)] = []

    init?(image: UIImage, upscale: Bool) {
        let sw = image.size.width * image.scale, sh = image.size.height * image.scale
        guard sw > 1, sh > 1 else { return nil }
        let k = min(upscale ? 2 : 1, (upscale ? 2048 : 1536) / max(sw, sh))
        let size = CGSize(width: (sw * k).rounded(), height: (sh * k).rounded())
        let f = UIGraphicsImageRendererFormat(); f.scale = 1; f.opaque = false; f.preferredRange = .standard
        let upright = UIGraphicsImageRenderer(size: size, format: f).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        guard let cg = upright.cgImage else { return nil }
        let width = Int(size.width), height = Int(size.height)
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let ok = data.withUnsafeMutableBytes { b -> Bool in
            guard let c = CGContext(data: b.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            c.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        for i in stride(from: 0, to: data.count, by: 4) {
            let a = Int(data[i + 3])
            if a > 0 && a < 255 { for c in 0..<3 { data[i + c] = UInt8(min(255, Int(data[i + c]) * 255 / a)) } }
        }
        w = width; h = height; px = data
    }

    func diff(_ a: Int, _ b: Int) -> Int {
        abs(Int(px[a*4]) - Int(px[b*4])) + abs(Int(px[a*4+1]) - Int(px[b*4+1])) + abs(Int(px[a*4+2]) - Int(px[b*4+2]))
    }
    func isLine(_ p: Int) -> Bool { Int(px[p*4]) * 3 + Int(px[p*4+1]) * 6 + Int(px[p*4+2]) < 700 }

    mutating func removeBackground() {
        if #available(iOS 17.0, *), visionCut() { return }
        // Flat background: flood in from the border
        var queue: [Int] = [], seen = [Bool](repeating: false, count: w * h)
        for p in 0..<(w * h) where p < w || p >= w * (h - 1) || p % w == 0 || p % w == w - 1 {
            if diff(p, 0) < 40 { seen[p] = true; queue.append(p) }
        }
        var head = 0
        while head < queue.count {
            let p = queue[head]; head += 1
            neighbours(p, w, h) { n in if !seen[n] && diff(n, p) < 18 && diff(n, 0) < 60 { seen[n] = true; queue.append(n) } }
        }
        for p in queue { px[p*4+3] = 0 }
    }

    @available(iOS 17.0, *)
    mutating func visionCut() -> Bool {
        guard let provider = CGDataProvider(data: Data(px) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return false }
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cg)
        guard (try? handler.perform([request])) != nil, let r = request.results?.first,
              let mask = try? r.generateScaledMaskForImage(forInstances: r.allInstances, from: handler) else { return false }
        guard CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent32Float,
              CVPixelBufferGetWidth(mask) == w, CVPixelBufferGetHeight(mask) == h else { return false }
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else { return false }
        let row = CVPixelBufferGetBytesPerRow(mask)
        for y in 0..<h {
            let line = base.advanced(by: y * row).assumingMemoryBound(to: Float.self)
            for x in 0..<w where line[x] < 0.5 { px[(y * w + x) * 4 + 3] = 0 }
        }
        return true
    }

    /// Pieces = flat colour areas enclosed by line art. Lines are then shared out to the nearest piece.
    mutating func segment() {
        let n = w * h, minArea = max(40, n / 5000)
        labels = [Int32](repeating: -1, count: n); mean = []
        var tried = [Bool](repeating: false, count: n)
        for s in 0..<n where !tried[s] && px[s*4+3] > 20 && !isLine(s) {
            let id = Int32(mean.count)
            var q = [s], head = 0, sum = (0, 0, 0)
            tried[s] = true; labels[s] = id
            while head < q.count {
                let p = q[head]; head += 1
                sum.0 += Int(px[p*4]); sum.1 += Int(px[p*4+1]); sum.2 += Int(px[p*4+2])
                neighbours(p, w, h) { m in
                    if !tried[m] && px[m*4+3] > 20 && !isLine(m) && diff(m, p) < 28 && diff(m, s) < 70 { tried[m] = true; labels[m] = id; q.append(m) }
                }
            }
            if q.count < minArea { for p in q { labels[p] = -1 } }
            else { mean.append((sum.0 / q.count, sum.1 / q.count, sum.2 / q.count)) }
        }
        var q = (0..<n).filter { labels[$0] >= 0 }, head = 0
        while head < q.count {
            let p = q[head]; head += 1
            neighbours(p, w, h) { m in if labels[m] < 0 && px[m*4+3] > 20 { labels[m] = labels[p]; q.append(m) } }
        }
    }

    func preview(_ groups: [PartGroup], only: PartGroup?) -> UIImage? {
        var out = px
        for p in 0..<(w * h) {
            let l = Int(labels[p])
            let g: PartGroup = l < 0 ? .unsorted : groups[l]
            if let o = only, o != g || l < 0 { out[p*4+3] = 0; continue }
            if only == nil && g != .unsorted {
                out[p*4] = UInt8((Int(out[p*4]) + g.rgb.0) / 2)
                out[p*4+1] = UInt8((Int(out[p*4+1]) + g.rgb.1) / 2)
                out[p*4+2] = UInt8((Int(out[p*4+2]) + g.rgb.2) / 2)
            }
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: layered PSD (uncompressed), opens in After Effects and Photoshop
    func psd(groups: [PartGroup], strands: Bool, extend: Bool) -> Data {
        struct Layer { let name: String; let rank: Int; var pixels: [Int] }
        var map: [Int: Layer] = [:]
        for p in 0..<(w * h) where labels[p] >= 0 {
            let l = Int(labels[p]), g = groups[l]
            let split = g == .unsorted || (g == .hair && strands)
            let key = g.rawValue * 1_000_000 + (split ? l + 1 : 0)
            map[key, default: Layer(name: split ? "\(g.name) \(l + 1)" : g.name, rank: g.rawValue, pixels: [])].pixels.append(p)
        }
        let layers = map.sorted { $0.key < $1.key }.map { $0.value }
        var records = Data(), planes = Data()
        for layer in layers {
            var colour: [Int: Int] = [:]                  // canvas pixel -> source pixel
            for p in layer.pixels { colour[p] = p }
            if extend && [.body, .clothes, .face].contains(PartGroup(rawValue: layer.rank) ?? .unsorted) {
                var front = layer.pixels.filter { !isLine($0) }
                for _ in 0..<max(8, w / 40) {
                    var next: [Int] = []
                    for p in front {
                        neighbours(p, w, h) { m in
                            if colour[m] == nil && labels[m] >= 0 && groups[Int(labels[m])].rawValue > layer.rank { colour[m] = colour[p]; next.append(m) }
                        }
                    }
                    front = next
                }
            }
            var x0 = w, y0 = h, x1 = 0, y1 = 0
            for p in colour.keys { x0 = min(x0, p % w); x1 = max(x1, p % w + 1); y0 = min(y0, p / w); y1 = max(y1, p / w + 1) }
            let lw = x1 - x0, area = lw * (y1 - y0)
            var ch = [[UInt8]](repeating: [UInt8](repeating: 0, count: area), count: 4)
            for (p, s) in colour {
                let i = (p / w - y0) * lw + p % w - x0
                ch[0][i] = px[s*4+3]
                for c in 0..<3 { ch[c+1][i] = px[s*4+c] }
            }
            for v in [y0, x0, y1, x1] { records.be32(v) }
            records.be16(4)
            for id in [-1, 0, 1, 2] { records.be16(id); records.be32(area + 2) }
            records.append(contentsOf: Array("8BIMnorm".utf8)); records.append(contentsOf: [255, 0, 0, 0])
            var name = [UInt8(layer.name.utf8.count)] + Array(layer.name.utf8)
            while name.count % 4 != 0 { name.append(0) }
            records.be32(8 + name.count); records.be32(0); records.be32(0); records.append(contentsOf: name)
            for c in ch { planes.be16(0); planes.append(contentsOf: c) }
        }
        var info = Data()
        info.be16(-layers.count); info.append(records); info.append(planes)
        if info.count % 2 != 0 { info.append(0) }
        var d = Data("8BPS".utf8)
        d.be16(1); d.append(Data(count: 6)); d.be16(4); d.be32(h); d.be32(w); d.be16(8); d.be16(3)
        d.be32(0); d.be32(0)
        d.be32(info.count + 8); d.be32(info.count); d.append(info); d.be32(0)
        d.be16(0)
        for c in 0..<4 { d.append(contentsOf: stride(from: c, to: px.count, by: 4).map { px[$0] }) }
        return d
    }
}

private extension Data {
    mutating func be16(_ v: Int) { append(UInt8((v >> 8) & 255)); append(UInt8(v & 255)) }
    mutating func be32(_ v: Int) { be16(v >> 16); be16(v) }
}

struct PartsStudioView: View {
    let onClose: () -> Void
    @State private var pick: PhotosPickerItem?
    @State private var source: UIImage?
    @State private var bitmap: PartsBitmap?
    @State private var groups: [PartGroup] = []
    @State private var shown: UIImage?
    @State private var brush = PartGroup.hair
    @State private var removeBG = true
    @State private var upscale = false
    @State private var strands = true
    @State private var extend = true
    @State private var sameColour = true
    @State private var solo = false
    @State private var busy = false
    @State private var file: URL?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 12) {
                    HStack {
                        Button(action: onClose) { Image(systemName: "chevron.left") }
                        Text("PARTS STUDIO").font(.system(size: 17, weight: .heavy)).tracking(1.5)
                        Spacer()
                        PhotosPicker("Choose image", selection: $pick, matching: .images)
                    }
                    Toggle("Remove the background first", isOn: $removeBG)
                    Toggle("Upscale first: 2x", isOn: $upscale)
                    Button(busy ? "Working…" : "Make Layers", action: make)
                        .buttonStyle(.borderedProminent).disabled(source == nil || busy)
                    if let img = shown ?? source {
                        Image(uiImage: img).resizable().scaledToFit()
                            .overlay(GeometryReader { g in
                                Color.clear.contentShape(Rectangle())
                                    .gesture(SpatialTapGesture().onEnded { tap($0.location, in: g.size) })
                            })
                            .background(Color(white: 0.12))
                    }
                    if bitmap != nil {
                        Text("Pick a part, then tap pieces in the picture.").font(.footnote).foregroundColor(.gray)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                ForEach(PartGroup.allCases, id: \.rawValue) { g in
                                    Button(g.name) { brush = g; redraw() }
                                        .buttonStyle(.bordered).tint(brush == g ? .cyan : .gray)
                                }
                            }
                        }
                        Toggle("Tap selects every piece of that colour", isOn: $sameColour)
                        Toggle("Show only this part", isOn: $solo)
                        Toggle("Keep hair strands separate", isOn: $strands)
                        Toggle("Extend under upper layers", isOn: $extend)
                        Button("Export layered PSD", action: export).buttonStyle(.borderedProminent).disabled(busy)
                        if let f = file { ShareLink("Share \(f.lastPathComponent)", item: f) }
                    }
                }
                .padding(14)
            }
        }
        .foregroundColor(.white).tint(.cyan)
        .onChange(of: pick) { item in
            Task { @MainActor in
                guard let d = try? await item?.loadTransferable(type: Data.self), let i = UIImage(data: d) else { return }
                source = i; bitmap = nil; shown = nil; file = nil
            }
        }
        .onChange(of: solo) { _ in redraw() }
        .onChange(of: strands) { _ in file = nil }
        .onChange(of: extend) { _ in file = nil }
    }

    func make() {
        guard let img = source else { return }
        busy = true; file = nil
        let cut = removeBG, up = upscale
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> PartsBitmap? in
                guard var b = PartsBitmap(image: img, upscale: up) else { return nil }
                if cut { b.removeBackground() }
                b.segment()
                return b
            }.value
            busy = false
            guard let b = result, img === source else { return }
            bitmap = b; groups = Array(repeating: .unsorted, count: b.mean.count); redraw()
        }
    }

    func redraw() { shown = bitmap?.preview(groups, only: solo ? brush : nil) }

    func tap(_ point: CGPoint, in size: CGSize) {
        guard let b = bitmap, !solo, !busy, size.width > 0, size.height > 0 else { return }
        let x = Int(point.x / size.width * CGFloat(b.w)), y = Int(point.y / size.height * CGFloat(b.h))
        guard x >= 0, x < b.w, y >= 0, y < b.h else { return }
        let l = Int(b.labels[y * b.w + x])
        guard l >= 0 else { return }
        let m = b.mean[l]
        for i in groups.indices {
            let o = b.mean[i]
            if i == l || (sameColour && abs(o.0 - m.0) + abs(o.1 - m.1) + abs(o.2 - m.2) < 36) { groups[i] = brush }
        }
        file = nil; redraw()
    }

    func export() {
        guard let b = bitmap else { return }
        busy = true
        let g = groups, s = strands, e = extend
        Task { @MainActor in
            let url = await Task.detached { () -> URL? in
                let u = FileManager.default.temporaryDirectory.appendingPathComponent("parts.psd")
                return (try? b.psd(groups: g, strands: s, extend: e).write(to: u)) == nil ? nil : u
            }.value
            busy = false; file = url
        }
    }
}
