import SwiftUI
import PhotosUI
import CoreML
import Vision
import CoreImage
import Compression
import UniformTypeIdentifiers
import os

func unzip(_ url: URL, to dir: URL) throws {
    let d = [UInt8](try Data(contentsOf: url))
    func le(_ o: Int, _ n: Int) -> Int { (0..<n).reduce(0) { $0 | Int(d[o + $1]) << (8 * $1) } }
    guard d.count > 22, let end = stride(from: d.count - 22, through: 0, by: -1).first(where: { le($0, 4) == 0x06054b50 }) else { throw Failure("Bad zip") }
    var p = le(end + 16, 4)
    for _ in 0..<le(end + 10, 2) {
        let method = le(p + 10, 2), packed = le(p + 20, 4), size = le(p + 24, 4), n = le(p + 28, 2), local = le(p + 42, 4)
        let name = String(decoding: d[(p + 46)..<(p + 46 + n)], as: UTF8.self)
        p += 46 + n + le(p + 30, 2) + le(p + 32, 2)
        if name.hasSuffix("/") || name.contains("..") || name.hasPrefix("__MACOSX") { continue }
        let start = local + 30 + le(local + 26, 2) + le(local + 28, 2)
        var bytes = [UInt8](d[start..<(start + packed)])
        if method == 8 {
            var out = [UInt8](repeating: 0, count: size)
            guard compression_decode_buffer(&out, size, bytes, packed, nil, COMPRESSION_ZLIB) == size else { throw Failure("Unzip failed") }
            bytes = out
        }
        let file = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes).write(to: file)
    }
}

/// Tiled anime super-resolution, capped at 2048 px; skipped for large images or low memory.
private func upscale(_ image: UIImage) throws -> UIImage {
    let sw = image.size.width * image.scale, sh = image.size.height * image.scale
    guard max(sw, sh) < 1536, os_proc_available_memory() > 900_000_000 else { return image }
    let model = try MLModel(contentsOf: ModelStore.compiled("Upscale"))
    guard let input = model.modelDescription.inputDescriptionsByName.first, let c = input.value.imageConstraint else { throw Failure("Upscaler input") }
    let tile = c.pixelsWide, k = min(4, 2048 / max(sw, sh))
    let f = UIGraphicsImageRendererFormat(); f.scale = 1
    let square = CGSize(width: tile, height: tile)
    var failure: Error?
    let result = UIGraphicsImageRenderer(size: CGSize(width: sw * k, height: sh * k), format: f).image { ctx in
        for y in stride(from: 0, to: Int(sh), by: tile - 32) {
            for x in stride(from: 0, to: Int(sw), by: tile - 32) {
                autoreleasepool {
                    do {
                        let t = UIGraphicsImageRenderer(size: square, format: f).image { g in
                            UIColor.white.setFill(); g.fill(CGRect(origin: .zero, size: square))
                            image.draw(in: CGRect(x: CGFloat(-x), y: CGFloat(-y), width: sw, height: sh))
                        }
                        let value = try MLFeatureValue(cgImage: t.cgImage!, constraint: c, options: nil)
                        let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [input.key: value]))
                        guard let name = out.featureNames.first, let buf = out.featureValue(for: name)?.imageBufferValue else { throw Failure("Upscaler output") }
                        let ci = CIImage(cvPixelBuffer: buf)
                        guard let cg = CIContext().createCGImage(ci, from: ci.extent) else { throw Failure("Upscaler image") }
                        ctx.cgContext.saveGState()
                        ctx.cgContext.clip(to: CGRect(x: CGFloat(x == 0 ? 0 : x + 16) * k, y: CGFloat(y == 0 ? 0 : y + 16) * k, width: CGFloat(tile) * k, height: CGFloat(tile) * k))
                        UIImage(cgImage: cg).draw(in: CGRect(x: CGFloat(x) * k, y: CGFloat(y) * k, width: CGFloat(tile) * k, height: CGFloat(tile) * k))
                        ctx.cgContext.restoreGState()
                    } catch { failure = error }
                }
            }
        }
    }
    if let e = failure { throw e }
    return result
}

private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

// MARK: - Model download (runs once, then everything is offline)
private enum ModelStore {
    static var tier: Int { min(2, max(0, UserDefaults.standard.integer(forKey: "partsTier"))) }
    static var sam: String { ["Small", "BasePlus", "Large"][tier] }
    static var sizeText: String { ["about 0.33 GB", "about 0.4 GB", "about 0.7 GB"][tier] }
    static var models: [(String, String)] { [("Parts", "VioletXF/manga-character-parts-coreml"), ("LaMa", "singletonstudio/LaMa-CoreML")] + ["ImageEncoder", "PromptEncoder", "MaskDecoder"].map { ("SAM2_1\(ModelStore.sam)\($0)FLOAT16", "apple/coreml-sam2.1-\(ModelStore.sam.lowercased())") } }
    static var dir: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("PartsModels") }
    static func compiled(_ n: String) -> URL { dir.appendingPathComponent("\(n).mlmodelc") }
    static var installed: Bool { (models.map { $0.0 } + ["Upscale"]).allSatisfy { FileManager.default.fileExists(atPath: compiled($0).path) } }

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
        if !fm.fileExists(atPath: compiled("Upscale").path) {
            await status("Downloading upscaler…")
            let link = URL(string: "https://huggingface.co/ddutchie/archwiz-upscalers/resolve/main/RealESRGAN_x4plus_anime_6B.mlpackage.zip")!
            let (zip, resp) = try await URLSession.shared.download(from: link)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("Download failed: upscaler") }
            let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try unzip(zip, to: folder)
            guard let pack = fm.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap({ $0 as? URL }).first(where: { $0.pathExtension == "mlpackage" }) else { throw Failure("No model in zip") }
            let built = try await MLModel.compileModel(at: pack)
            try fm.moveItem(at: built, to: compiled("Upscale"))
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
    var cutStrands = false
    var prune = true
    var hard = false              // pixel art: no soft edges, repaint in the source palette
    let w: Int, h: Int
    var px: [UInt8]              // RGBA; alpha 0 = background
    var part: [Int] = []         // per pixel, -1 = background
    static let names = ["back hair", "topwear", "neck", "face", "mouth", "nose", "irides", "eyebrow", "front hair", "handwear"]
    // 19 face-parsing classes -> layer (ears and earrings join Face, glasses join Eyes)
    static let map = [1, 3, 7, 7, 6, 6, 6, 3, 3, 3, 5, 4, 4, 4, 2, 1, 1, 8, 8]

    init(_ image: UIImage) throws {
        let sw = image.size.width * image.scale, sh = image.size.height * image.scale
        let k = min(1, 2048 / max(sw, sh))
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
            for x in 0..<w {
                let v = max(0, min(1, row[x]))                 // soft matte edge
                px[(y * w + x) * 4 + 3] = v < 0.05 ? 0 : UInt8(v * 255)
            }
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
        clean(minArea: side * side * 15 / 10000)
        splitHair()
    }

    func around(_ p: Int) -> [Int] {
        [p % w > 0 ? p - 1 : p, p % w < w - 1 ? p + 1 : p, p >= w ? p - w : p, p < w * (h - 1) ? p + w : p]
    }

    /// Merges small islands into the neighbouring layer.
    mutating func clean(minArea: Int) {
        var seen = [Bool](repeating: false, count: w * h)
        for s in 0..<(w * h) where part[s] >= 0 && !seen[s] {
            let id = part[s]
            var q = [s], head = 0, near = [Int](repeating: 0, count: 9)
            seen[s] = true
            while head < q.count {
                let p = q[head]; head += 1
                for n in around(p) {
                    if part[n] == id { if !seen[n] { seen[n] = true; q.append(n) } }
                    else if part[n] >= 0 { near[part[n]] += 1 }
                }
            }
            if q.count < minArea, let best = near.indices.max(by: { near[$0] < near[$1] }), near[best] > 0 {
                for p in q { part[p] = best }
            }
        }
    }

    /// Hair over the face or above it is front hair, the rest is back hair.
    mutating func splitHair() {
        guard let f = box([3]) else { return }
        let fw = Double(f.2 - f.0 + 1), fh = Double(f.3 - f.1 + 1)
        let cx = Double(f.0 + f.2) / 2, cy = Double(f.1 + f.3) / 2 - fh * 0.15
        for p in 0..<(w * h) where part[p] == 8 && p / w >= f.1 {
            let dx = (Double(p % w) - cx) / (fw * 0.6), dy = (Double(p / w) - cy) / (fh * 0.75)
            if dx * dx + dy * dy > 1 { part[p] = 0 }
        }
    }

    /// Pixels of `into` layers within `steps` of layer `id`, with their distance.
    func ring(_ id: Int, _ steps: Int, _ into: Set<Int>) -> [(Int, Int)] {
        var seen = [Bool](repeating: false, count: w * h), out: [(Int, Int)] = []
        var front = (0..<(w * h)).filter { part[$0] == id }
        for d in 0..<max(0, steps) {
            var next: [Int] = []
            for p in front {
                for n in around(p) where !seen[n] && into.contains(part[n]) { seen[n] = true; next.append(n); out.append((n, d)) }
            }
            front = next
        }
        return out
    }

    typealias Oval = (x: Double, y: Double, rx: Double, ry: Double)

    func each(_ o: Oval, _ limit: Double, _ body: (Int, Double) -> Void) {
        for y in stride(from: max(0, Int(o.y - o.ry * limit)), through: min(h - 1, Int(o.y + o.ry * limit)), by: 1) {
            for x in stride(from: max(0, Int(o.x - o.rx * limit)), through: min(w - 1, Int(o.x + o.rx * limit)), by: 1) {
                let a = (Double(x) - o.x) / o.rx, b = (Double(y) - o.y) / o.ry
                let d = (a * a + b * b).squareRoot()
                if d <= limit { body(y * w + x, d) }
            }
        }
    }

    /// Feature regions: from the parser when it found them, otherwise placed from face and eye positions.
    func features() -> [Int: [Oval]] {
        guard let b = box([3, 4, 5, 6, 7]) else { return [:] }
        let fw = Double(b.2 - b.0 + 1), fh = Double(b.3 - b.1 + 1), mid = Double(b.0 + b.2) / 2, top = Double(b.1)
        func found(_ id: Int, _ keep: (Double) -> Bool) -> Oval? {
            var x0 = w, y0 = h, x1 = -1, y1 = -1
            for p in 0..<(w * h) where part[p] == id && keep(Double(p % w)) {
                x0 = min(x0, p % w); x1 = max(x1, p % w); y0 = min(y0, p / w); y1 = max(y1, p / w)
            }
            guard x1 >= 0, Double(x1 - x0) > fw * 0.05 else { return nil }
            return (Double(x0 + x1) / 2, Double(y0 + y1) / 2, max(fw * 0.1, Double(x1 - x0) * 0.65), max(fh * 0.07, Double(y1 - y0) * 0.7))
        }
        let left: Oval = found(6, { $0 < mid }) ?? (mid - fw * 0.22, top + fh * 0.5, fw * 0.15, fh * 0.1)
        let right: Oval = found(6, { $0 >= mid }) ?? (mid + fw * 0.22, top + fh * 0.5, fw * 0.15, fh * 0.1)
        let brows: [Oval] = [left, right].map { e -> Oval in (e.x, e.y - e.ry * 2.3, e.rx * 1.1, max(fh * 0.1, e.ry * 1.1)) }
        let mouth: Oval = found(4, { _ in true }) ?? (mid, top + fh * 0.82, fw * 0.14, fh * 0.07)
        let ey = (left.y + right.y) / 2
        let nose: Oval = ((left.x + right.x) / 2, ey + (mouth.y - ey) * 0.55, fw * 0.08, fh * 0.09)
        return [4: [mouth], 5: [nose], 6: [left, right], 7: brows]
    }

    /// Convex outline of the given layers, used as the full shape of a partly hidden one.
    func hull(_ ids: Set<Int>) -> [Bool] {
        typealias P = (x: Int, y: Int)
        var points: [P] = [], mask = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            let row = (0..<w).filter { ids.contains(part[y * w + $0]) }
            if let a = row.first, let b = row.last { points.append((a, y)); points.append((b, y)) }
        }
        guard points.count > 2 else { return mask }
        points.sort { $0.x != $1.x ? $0.x < $1.x : $0.y < $1.y }
        func chain(_ list: [P]) -> [P] {
            var c: [P] = []
            for p in list {
                while c.count > 1 {
                    let a = c[c.count - 2], b = c[c.count - 1]
                    if (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x) > 0 { break }
                    c.removeLast()
                }
                c.append(p)
            }
            return Array(c.dropLast())
        }
        let poly = chain(points) + chain(points.reversed())
        var lo = [Int](repeating: w, count: h), hi = [Int](repeating: -1, count: h)
        for i in poly.indices {
            let a = poly[i], b = poly[(i + 1) % poly.count]
            for y in min(a.y, b.y)...max(a.y, b.y) {
                let x = a.y == b.y ? a.x : a.x + (b.x - a.x) * (y - a.y) / (b.y - a.y)
                let other = a.y == b.y ? b.x : x
                lo[y] = min(lo[y], x, other); hi[y] = max(hi[y], x, other)
            }
        }
        for y in 0..<h { for x in stride(from: lo[y], through: hi[y], by: 1) { mask[y * w + x] = true } }
        return mask
    }

    /// Area of a lower layer that LaMa must repaint.
    func hidden(_ id: Int, _ ovals: [Int: [Oval]]) -> [Bool] {
        var hole = [Bool](repeating: false, count: w * h)
        if id <= 1 {                                  // whole head silhouette / whole torso
            let shape = hull(id == 0 ? [0, 8] : [1, 2])
            for p in 0..<(w * h) where shape[p] && part[p] > id { hole[p] = true }
        }
        if id == 2 {
            let height = box([3]).map { $0.3 - $0.1 } ?? h / 4
            for (p, _) in ring(2, max(20, height / 4), [3, 4, 5, 6, 7, 8]) { hole[p] = true }
        }
        guard id == 3, let b = box([3]) else { return hole }
        let height = Double(b.3 - b.1), top = Double(b.1) - height * 0.45
        let face: Oval = (Double(b.0 + b.2) / 2, (top + Double(b.3)) / 2, max(1, Double(b.2 - b.0) / 2), max(1, (Double(b.3) - top) / 2))
        each(face, 1) { p, _ in if part[p] > 3 { hole[p] = true } }
        // Leftover ink inside the face (lashes, brow and nose lines) is masked too
        let skin = (0..<3).map { c -> Int in
            let v = (0..<(w * h)).filter { part[$0] == 3 }.map { Int(px[$0 * 4 + c]) }.sorted()
            return v.isEmpty ? 0 : v[v.count / 2]
        }
        let r = max(2, w / 300)
        each(face, 0.8) { p, _ in
            guard part[p] == 3, (0..<3).reduce(0, { $0 + abs(Int(px[p * 4 + $1]) - skin[$1]) }) > 80 else { return }
            for dy in -r...r {
                for dx in -r...r {
                    let n = p + dy * w + dx
                    if n >= 0 && n < w * h && part[n] >= 3 { hole[n] = true }
                }
            }
        }
        for o in ovals.values.joined() { each(o, 1.3) { p, _ in if part[p] >= 3 { hole[p] = true } } }
        return hole
    }

    /// Soft outer edge, then 4 px of colour bleed under alpha 0 to stop halos.
    func finish(_ layer: inout [UInt8]) {
        let solid = (0..<(w * h)).filter { layer[$0 * 4 + 3] > 0 }
        var seen = [Bool](repeating: false, count: w * h)
        for p in solid { seen[p] = true }
        var front = solid
        for step in 0..<4 {
            var next: [Int] = []
            for p in front {
                for n in around(p) where !seen[n] {
                    seen[n] = true; next.append(n)
                    let soft = !hard && step == 0 && px[n * 4 + 3] > 0
                    for c in 0..<3 { layer[n * 4 + c] = soft ? px[n * 4 + c] : layer[p * 4 + c] }
                    if soft { layer[n * 4 + 3] = px[n * 4 + 3] / 3 }
                }
            }
            front = next
        }
    }

    /// Mouth, nose and brows are thin lines: take whatever differs from skin, minus hair strands running through.
    func lineArt(_ list: [Oval]) -> [UInt8] {
        let skin = (0..<3).map { c -> Int in
            let v = (0..<(w * h)).filter { part[$0] == 3 }.map { Int(px[$0 * 4 + c]) }.sorted()
            return v.isEmpty ? 200 : v[v.count / 2]
        }
        func ink(_ p: Int) -> Bool { px[p * 4 + 3] > 0 && abs(Int(px[p * 4]) - skin[0]) + abs(Int(px[p * 4 + 1]) - skin[1]) + abs(Int(px[p * 4 + 2]) - skin[2]) > 60 }
        var keep = [Bool](repeating: false, count: w * h), strand = keep
        for o in list {
            each(o, 1.1) { p, _ in if ink(p) { keep[p] = true } }
            let top = max(0, Int(o.y - 2 * o.ry)), bottom = min(h - 1, Int(o.y + 2 * o.ry))
            for x in stride(from: max(0, Int(o.x - 1.1 * o.rx)), through: min(w - 1, Int(o.x + 1.1 * o.rx)), by: 1) {
                var start = top
                for y in stride(from: top, through: bottom + 1, by: 1) {
                    if y <= bottom && ink(y * w + x) { continue }
                    if Double(y - start) > o.ry * 1.2 {           // a tall run is hair, not a brow or lip
                        for k in start..<y { for dx in -4...4 where x + dx >= 0 && x + dx < w { strand[k * w + x + dx] = true } }
                    }
                    start = y + 1
                }
            }
        }
        for p in 0..<(w * h) where strand[p] { keep[p] = false }
        keep = dilate(keep, steps: 2) { px[$0 * 4 + 3] > 0 && !strand[$0] }
        var out = [UInt8](repeating: 0, count: w * h * 4)
        for p in 0..<(w * h) where keep[p] { for c in 0..<4 { out[p * 4 + c] = px[p * 4 + c] } }
        return out
    }

    /// Splits one eye into layers. Hidden parts of the iris and eye white are filled with their flat colour.
    func eyeLayers(_ o: Oval, _ side: String) -> [(String, [UInt8])] {
        let skin = (0..<3).map { c -> Int in
            let v = (0..<(w * h)).filter { part[$0] == 3 }.map { Int(px[$0 * 4 + c]) }.sorted()
            return v.isEmpty ? 200 : v[v.count / 2]
        }
        var ink = [Bool](repeating: false, count: w * h), white = ink
        each(o, 1.15) { p, _ in
            guard px[p * 4 + 3] > 0 else { return }
            let c = (0..<3).map { Int(px[p * 4 + $0]) }
            if c.min()! > 185 && c.max()! - c.min()! < 30 { white[p] = true }
            else if part[p] != 0 && part[p] != 8 && abs(c[0] - skin[0]) + abs(c[1] - skin[1]) + abs(c[2] - skin[2]) > 60 { ink[p] = true }
        }
        // the iris is the tallest solid run of ink
        var cx = Int(o.x), cy = Int(o.y), tall = 0
        for x in stride(from: max(0, Int(o.x - o.rx)), through: min(w - 1, Int(o.x + o.rx)), by: 1) {
            var run = 0
            for y in stride(from: max(0, Int(o.y - 1.2 * o.ry)), through: min(h - 1, Int(o.y + 1.2 * o.ry)), by: 1) {
                run = ink[y * w + x] ? run + 1 : 0
                if run > tall { tall = run; cx = x; cy = y - run / 2 }
            }
        }
        let radius = Double(max(2, tall / 2))
        let iris: Oval = (Double(cx), Double(cy), radius, radius)
        var disc = [Bool](repeating: false, count: w * h)
        each(iris, 1) { p, _ in disc[p] = true }
        func middle(_ list: [Int]) -> [UInt8] {
            (0..<3).map { c -> UInt8 in
                let v = list.map { px[$0 * 4 + c] }.sorted()
                return v.isEmpty ? (c == 0 ? 40 : 40) : v[v.count / 2]
            }
        }
        let irisColour = middle((0..<(w * h)).filter { disc[$0] && ink[$0] })
        let whiteColour = middle((0..<(w * h)).filter { white[$0] && !disc[$0] })
        var sclera = [UInt8](repeating: 0, count: w * h * 4), full = sclera, pupil = sclera, lash = sclera, lower = sclera
        func copy(_ p: Int, _ out: inout [UInt8]) { for c in 0..<4 { out[p * 4 + c] = px[p * 4 + c] } }
        func flat(_ p: Int, _ colour: [UInt8], _ out: inout [UInt8]) { for c in 0..<3 { out[p * 4 + c] = colour[c] }; out[p * 4 + 3] = 255 }
        // eye white: everything between the top and bottom of white or iris in each column
        for x in stride(from: max(0, Int(o.x - 1.15 * o.rx)), through: min(w - 1, Int(o.x + 1.15 * o.rx)), by: 1) {
            let rows = (0..<h).filter { white[$0 * w + x] || (disc[$0 * w + x] && ink[$0 * w + x]) }
            if let a = rows.first, let b = rows.last { for y in a...b { flat(y * w + x, whiteColour, &sclera) } }
        }
        let whole: Oval = (o.x, o.y, o.rx * 0.8, o.ry * 0.7)
        each(whole, 1) { p, _ in flat(p, whiteColour, &sclera) }
        for p in 0..<(w * h) {
            if disc[p] { if ink[p] { copy(p, &full) } else { flat(p, irisColour, &full) } }
            let dx = Double(p % w - cx), dy = Double(p / w - cy)
            if disc[p] && (dx * dx + dy * dy <= radius * radius * 0.25 || white[p]) && (ink[p] || white[p]) { copy(p, &pupil) }
            if ink[p] && !disc[p] { if p / w < cy { copy(p, &lash) } else { copy(p, &lower) } }
        }
        return [("eyewhite-" + side, sclera), ("irides-" + side, full), ("pupil-" + side, pupil),
                ("lower-eyelid-" + side, lower), ("eyelash-" + side, lash)]
    }

    /// Numbered strands are the thin tips left over when the thick hair mass is opened away.
    func strands(_ layer: [UInt8]) -> [(String, [UInt8])] {
        let hair = (0..<(w * h)).map { layer[$0 * 4 + 3] > 0 }
        let radius = max(8, w / 60)
        var core = hair
        var set = (0..<(w * h)).filter { core[$0] }
        for _ in 0..<radius {
            let edge = set.filter { p in around(p).contains { !core[$0] } }
            for p in edge { core[p] = false }
            set = set.filter { core[$0] }
        }
        core = dilate(core, steps: radius + 2) { hair[$0] }
        var seen = core, pieces: [[Int]] = []
        var x0 = w, y0 = h, x1 = 0, y1 = 0
        for p in 0..<(w * h) where hair[p] { x0 = min(x0, p % w); x1 = max(x1, p % w); y0 = min(y0, p / w); y1 = max(y1, p / w) }
        let smallest = max(1, max(0, x1 - x0) * max(0, y1 - y0) * 15 / 1000)
        for start in 0..<(w * h) where hair[start] && !seen[start] {
            var queue = [start], head = 0
            seen[start] = true
            while head < queue.count {
                for n in around(queue[head]) where hair[n] && !seen[n] { seen[n] = true; queue.append(n) }
                head += 1
            }
            if queue.count >= smallest { pieces.append(queue) } else { for p in queue { core[p] = true } }
        }
        pieces.sort { (a: [Int], b: [Int]) -> Bool in a.map { $0 % w }.reduce(0, +) / a.count < b.map { $0 % w }.reduce(0, +) / b.count }
        var base = layer
        for piece in pieces { for p in piece { base[p * 4 + 3] = 0 } }
        var result = [("Hair base", base)]
        for (i, piece) in pieces.prefix(20).enumerated() {
            var out = [UInt8](repeating: 0, count: w * h * 4)
            for p in piece { for c in 0..<4 { out[p * 4 + c] = layer[p * 4 + c] } }
            result.append((String(format: "Hair strand %02d", i + 1), out))
        }
        return result
    }

    /// Cuts speech bubbles: the white area around any recognised text, plus its outline.
    mutating func removeBubbles() throws {
        var opaque = px
        for i in stride(from: 3, to: opaque.count, by: 4) { opaque[i] = 255 }
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        try VNImageRequestHandler(cgImage: try makeImage(opaque, w, h)).perform([request])
        func bright(_ p: Int) -> Bool { Int(px[p * 4]) + Int(px[p * 4 + 1]) + Int(px[p * 4 + 2]) > 690 }
        for text in request.results ?? [] {
            let b = text.boundingBox
            var seed = [Bool](repeating: false, count: w * h)
            for y in max(0, Int((1 - b.maxY) * CGFloat(h)))..<min(h, Int((1 - b.minY) * CGFloat(h))) {
                for x in max(0, Int(b.minX * CGFloat(w)))..<min(w, Int(b.maxX * CGFloat(w))) { seed[y * w + x] = true }
            }
            let inside = dilate(seed, steps: w + h) { bright($0) }
            if inside.filter({ $0 }).count < w * h * 35 / 100 {     // bigger than this is a background, not a bubble
                let bubble = dilate(inside, steps: 5) { _ in true }
                for p in 0..<(w * h) where bubble[p] { px[p * 4 + 3] = 0 }
            }
        }
    }

    /// Removes white regions touching the picture edge (background, open bubbles), then small floating leftovers.
    mutating func pruneWhite() {
        let n = w * h
        func bright(_ p: Int) -> Bool { px[p * 4 + 3] > 0 && Int(px[p * 4]) + Int(px[p * 4 + 1]) + Int(px[p * 4 + 2]) > 690 }
        let edge = (0..<n).map { p -> Bool in (p < w || p >= n - w || p % w == 0 || p % w == w - 1) && bright(p) }
        let white = dilate(edge, steps: w + h) { bright($0) }
        for p in 0..<n where white[p] { px[p * 4 + 3] = 0 }
        var seen = [Bool](repeating: false, count: n), pieces: [[Int]] = []
        for start in 0..<n where px[start * 4 + 3] > 0 && !seen[start] {
            var queue = [start], head = 0
            seen[start] = true
            while head < queue.count {
                for q in around(queue[head]) where px[q * 4 + 3] > 0 && !seen[q] { seen[q] = true; queue.append(q) }
                head += 1
            }
            pieces.append(queue)
        }
        let largest = pieces.map { $0.count }.max() ?? 0
        for piece in pieces where piece.count * 10 < largest { for p in piece { px[p * 4 + 3] = 0 } }
    }

    /// A skin patch fenced off by line art that reaches from the face into the body is a hand or arm.
    mutating func claimArms() {
        let skin = (0..<3).map { c -> Int in
            let v = (0..<(w * h)).filter { part[$0] == 3 }.map { Int(px[$0 * 4 + c]) }.sorted()
            return v.isEmpty ? -999 : v[v.count / 2]
        }
        func isSkin(_ p: Int) -> Bool {
            (part[p] == 1 || part[p] == 3) && abs(Int(px[p * 4]) - skin[0]) + abs(Int(px[p * 4 + 1]) - skin[1]) + abs(Int(px[p * 4 + 2]) - skin[2]) < 60
        }
        var seen = [Bool](repeating: false, count: w * h), pieces: [[Int]] = []
        for start in 0..<(w * h) where !seen[start] && isSkin(start) {
            var queue = [start], head = 0
            seen[start] = true
            while head < queue.count {
                for q in around(queue[head]) where !seen[q] && isSkin(q) { seen[q] = true; queue.append(q) }
                head += 1
            }
            pieces.append(queue)
        }
        let faceArea = part.filter { $0 == 3 }.count
        pieces.sort { (a: [Int], b: [Int]) -> Bool in a.count > b.count }
        for piece in pieces.dropFirst() where piece.count * 1000 > faceArea * 15 {
            if piece.contains(where: { part[$0] == 1 }) && piece.contains(where: { part[$0] == 3 }) {
                for p in piece { part[p] = 9 }
            }
        }
    }

    /// Boxes around hands Vision can find (it is trained on real hands, so drawn ones may be missed).
    func handBoxes() throws -> [Oval] {
        var opaque = px
        for i in stride(from: 3, to: opaque.count, by: 4) { opaque[i] = 255 }
        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 4
        try VNImageRequestHandler(cgImage: try makeImage(opaque, w, h)).perform([request])
        return try (request.results ?? []).compactMap { hand -> Oval? in
            let points = try hand.recognizedPoints(.all).values.filter { $0.confidence > 0.3 }.map { $0.location }
            guard points.count > 4, let x0 = points.map({ $0.x }).min(), let x1 = points.map({ $0.x }).max(),
                  let y0 = points.map({ $0.y }).min(), let y1 = points.map({ $0.y }).max() else { return nil }
            return (Double(x0 + x1) / 2 * Double(w), (1 - Double(y0 + y1) / 2) * Double(h),
                    Double(x1 - x0) * 0.65 * Double(w), Double(y1 - y0) * 0.65 * Double(h))
        }
    }

    /// Grows a mask by `steps` pixels, only into pixels that `allow` accepts.
    func dilate(_ mask: [Bool], steps: Int, allow: (Int) -> Bool) -> [Bool] {
        var out = mask
        var front = (0..<(w * h)).filter { mask[$0] }
        for _ in 0..<steps {
            var next: [Int] = []
            for p in front { for n in around(p) where !out[n] && allow(n) { out[n] = true; next.append(n) } }
            front = next
            if front.isEmpty { break }
        }
        return out
    }

    /// Morphological closing, then enclosed holes are filled.
    func closed(_ mask: [Bool], _ r: Int) -> [Bool] {
        var out = dilate(mask, steps: r) { _ in true }
        var set = (0..<(w * h)).filter { out[$0] }
        for _ in 0..<r {
            let edge = set.filter { p in around(p).contains { !out[$0] } }
            for p in edge { out[p] = false }
            set = set.filter { out[$0] }
        }
        let border = (0..<(w * h)).map { p -> Bool in !out[p] && (p < w || p >= w * (h - 1) || p % w == 0 || p % w == w - 1) }
        let outside = dilate(border, steps: w * h) { !out[$0] }
        return outside.map { !$0 }
    }

    /// LaMa repaints the hidden area, seeing only this part's own colours.
    func redraw(_ layer: inout [UInt8], id: Int, hole: [Bool], erase: [Bool], lama: MLModel) throws {
        var x0 = w, y0 = h, x1 = 0, y1 = 0, sum = [0, 0, 0], count = 0
        for p in 0..<(w * h) where part[p] == id || hole[p] {
            x0 = min(x0, p % w); x1 = max(x1, p % w); y0 = min(y0, p / w); y1 = max(y1, p / w)
            if part[p] == id && !erase[p] { for c in 0..<3 { sum[c] += Int(px[p * 4 + c]) }; count += 1 }
        }
        guard count > 0, hole.contains(true) else { return }
        let side = max(x1 - x0, y1 - y0) * 11 / 10 + 8
        let ox = (x0 + x1 - side) / 2, oy = (y0 + y1 - side) / 2
        var img = [UInt8](repeating: 255, count: 800 * 800 * 4), mask = [UInt8](repeating: 0, count: 800 * 800)
        for j in 0..<800 {
            for i in 0..<800 {
                let x = ox + i * side / 800, y = oy + j * side / 800, q = j * 800 + i
                let p = x >= 0 && y >= 0 && x < w && y < h ? y * w + x : -1
                for c in 0..<3 { img[q * 4 + c] = p >= 0 && part[p] == id && !erase[p] ? px[p * 4 + c] : UInt8(sum[c] / count) }
                if p >= 0 && erase[p] { mask[q] = 255 }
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
        try UIImage(cgImage: try makeImage(out, 800, 800)).pngData()?.write(to: debugDir.appendingPathComponent("\(id)-3-lama-output.png"))
        var counts: [Int: Int] = [:]
        if hard {
            for p in 0..<(w * h) where part[p] == id && !erase[p] { counts[Int(px[p * 4]) << 16 | Int(px[p * 4 + 1]) << 8 | Int(px[p * 4 + 2]), default: 0] += 1 }
        }
        let palette = counts.sorted { $0.value > $1.value }.prefix(64).map { $0.key }
        func distance(_ c: Int, _ l: [UInt8], _ p: Int) -> Int {
            abs((c >> 16) - Int(l[p * 4])) + abs(((c >> 8) & 255) - Int(l[p * 4 + 1])) + abs((c & 255) - Int(l[p * 4 + 2]))
        }
        for p in 0..<(w * h) where hole[p] {
            let i = min(799, max(0, (p % w - ox) * 800 / side)), j = min(799, max(0, (p / w - oy) * 800 / side))
            for c in 0..<3 { layer[p * 4 + c] = out[(j * 800 + i) * 4 + c] }
            if let best = palette.min(by: { a, b in distance(a, layer, p) < distance(b, layer, p) }) {
                layer[p * 4] = UInt8(best >> 16); layer[p * 4 + 1] = UInt8((best >> 8) & 255); layer[p * 4 + 2] = UInt8(best & 255)
            }
            layer[p * 4 + 3] = 255
        }
    }

    var debugDir: URL { FileManager.default.temporaryDirectory.appendingPathComponent("parts-debug") }
    func debugMask(_ m: [Bool], _ name: String) throws {
        let image = UIImage(cgImage: try makeImage(m.map { $0 ? 255 : 0 }, w, h, gray: true))
        try image.pngData()?.write(to: debugDir.appendingPathComponent(name + ".png"))
    }

    private func load(_ name: String) throws -> MLModel {
        let c = MLModelConfiguration(); c.computeUnits = .all
        return try MLModel(contentsOf: ModelStore.compiled(name), configuration: c)
    }

    /// SAM 2.1 box prompts. The encoder is released before the small prompt and mask models load.
    func samMasks(_ boxes: [Oval]) throws -> [[Bool]] {
        // Encode only the region holding the prompts, so its detail isn't lost in a whole-canvas downscale
        let lx = boxes.map { $0.x - $0.rx }.min() ?? 0, hx = boxes.map { $0.x + $0.rx }.max() ?? Double(w)
        let ly = boxes.map { $0.y - $0.ry }.min() ?? 0, hy = boxes.map { $0.y + $0.ry }.max() ?? Double(h)
        let side = max(64, Int(max(hx - lx, hy - ly) * 1.25))
        let ox = Int((lx + hx) / 2) - side / 2, oy = Int((ly + hy) / 2) - side / 2
        var crop = [UInt8](repeating: 255, count: side * side * 4)
        for y in max(0, -oy)..<max(0, min(side, h - oy)) {
            for x in max(0, -ox)..<max(0, min(side, w - ox)) {
                for c in 0..<3 { crop[(y * side + x) * 4 + c] = px[((y + oy) * w + x + ox) * 4 + c] }
            }
        }
        let picture = try makeImage(crop, side, side)
        let image: MLFeatureProvider = try autoreleasepool {
            let encoder = try load("SAM2_1\(ModelStore.sam)ImageEncoderFLOAT16")
            guard let c = encoder.modelDescription.inputDescriptionsByName["image"]?.imageConstraint else { throw Failure("SAM encoder input") }
            let value = try MLFeatureValue(cgImage: picture, constraint: c, options: [.cropAndScale: VNImageCropAndScaleOption.scaleFill.rawValue])
            return try encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": value]))
        }
        let prompter = try load("SAM2_1\(ModelStore.sam)PromptEncoderFLOAT16"), decoder = try load("SAM2_1\(ModelStore.sam)MaskDecoderFLOAT16")
        return try boxes.map { o -> [Bool] in
            let points = try MLMultiArray(shape: [1, 2, 2], dataType: .float32), labels = try MLMultiArray(shape: [1, 2], dataType: .int32)
            let s = Double(side)
            let xy: [Double] = [(o.x - o.rx - Double(ox)) / s, (o.y - o.ry - Double(oy)) / s, (o.x + o.rx - Double(ox)) / s, (o.y + o.ry - Double(oy)) / s]
            for i in 0..<4 { points[i] = NSNumber(value: xy[i] * 1024) }
            labels[0] = 2; labels[1] = 3
            let prompt = try prompter.prediction(from: MLDictionaryFeatureProvider(dictionary: ["points": points, "labels": labels]))
            var feed: [String: Any] = [:]
            for key in decoder.modelDescription.inputDescriptionsByName.keys {
                let stem = ["sparse", "dense"].first { key.contains($0) }
                let source = stem.map { s in prompt.featureNames.first { $0.contains(s) } ?? key }
                guard let v = source.map({ prompt.featureValue(for: $0) }) ?? image.featureValue(for: key) else { throw Failure("SAM input \(key)") }
                feed[key] = v
            }
            let out = try decoder.prediction(from: MLDictionaryFeatureProvider(dictionary: feed))
            guard let masks = out.featureValue(for: "low_res_masks")?.multiArrayValue,
                  let scores = out.featureValue(for: "scores")?.multiArrayValue else { throw Failure("SAM output") }
            let best = (0..<3).max { scores[$0].floatValue < scores[$1].floatValue } ?? 0
            let low: [Float] = (0..<65536).map { masks[[0, best, $0 / 256, $0 % 256] as [NSNumber]].floatValue }
            return (0..<(w * h)).map { p -> Bool in        // smooth (bilinear) edges instead of 256 px blocks
                let cx = p % w - ox, cy = p / w - oy
                guard cx >= 0, cy >= 0, cx < side, cy < side else { return false }
                let x: Float = max(0, min(254.99, (Float(cx) + 0.5) * 256 / Float(side) - 0.5))
                let y: Float = max(0, min(254.99, (Float(cy) + 0.5) * 256 / Float(side) - 0.5))
                let i = Int(y) * 256 + Int(x), fx = x - Float(Int(x)), fy = y - Float(Int(y))
                let top: Float = low[i] * (1 - fx) + low[i + 1] * fx
                let bottom: Float = low[i + 256] * (1 - fx) + low[i + 257] * fx
                return top * (1 - fy) + bottom * fy > 0
            }
        }
    }

    func run() throws -> (URL, [PartLayer], Int) {
        var covered = [Bool](repeating: false, count: w * h)
        var copy = self
        if hard { for i in stride(from: 3, to: copy.px.count, by: 4) { copy.px[i] = copy.px[i] > 127 ? 255 : 0 } }
        try? FileManager.default.removeItem(at: debugDir)
        try FileManager.default.createDirectory(at: debugDir, withIntermediateDirectories: true)
        try autoreleasepool { try copy.removeBubbles() }
        if copy.prune { copy.pruneWhite() }
        try autoreleasepool { try copy.split(try load("Parts")) }
        var ovals = copy.features(), names = Splitter.names, sharp: [Int: [Bool]] = [:]
        let dropped: [Oval] = []
        let flat: [(Int, Oval)] = (4...7).flatMap { id in (ovals[id] ?? []).map { (id, $0) } }
        let hair: Oval? = copy.box([8]).map { b in (Double(b.0 + b.2) / 2, Double(b.1 + b.3) / 2, Double(b.2 - b.0) / 2, Double(b.3 - b.1) / 2) }
        let hands = (try? copy.handBoxes()) ?? []
        let masks = try autoreleasepool { try copy.samMasks(flat.map { $0.1 } + (hair.map { [$0] } ?? []) + hands) }
        if hair != nil {
            let m = masks[flat.count]          // add thin strands SAM sees right next to the parsed hair
            let face = copy.part.filter { $0 == 3 }.count
            if (0..<(w * h)).filter({ m[$0] && copy.part[$0] == 3 }).count * 10 < face * 3 {
                let near = copy.dilate(copy.part.map { $0 == 8 }, steps: 12) { copy.part[$0] == 1 || copy.part[$0] == 3 }
                for p in 0..<(w * h) where near[p] && m[p] { copy.part[p] = 8 }
            }
        }
        for m in masks.suffix(hands.count) {          // hands sit in front, so Face is repainted under them
            let face = copy.part.filter { $0 == 3 }.count
            let inHand = (0..<(w * h)).filter { m[$0] && copy.part[$0] >= 0 }
            if inHand.filter({ copy.part[$0] == 3 }).count * 2 < face { for p in inHand { copy.part[p] = 9 } }
        }
        copy.claimArms()
        if copy.part.contains(9) {                    // widen hands slightly so no rim is left on the cheek
            let grown = copy.dilate(copy.part.map { $0 == 9 }, steps: 3) { copy.part[$0] == 1 || copy.part[$0] == 3 }
            for p in 0..<(w * h) where grown[p] { copy.part[p] = 9 }
        }
        for (i, item) in flat.enumerated() {
            let (id, o) = item
            var inside: [Int] = [], area = 0
            copy.each(o, 1.15) { p, _ in area += 1; if masks[i][p] { inside.append(p) } }
            if inside.count * 4 > area * 3 { continue }          // SAM took the whole patch: keep the soft oval
            var m = sharp[id] ?? [Bool](repeating: false, count: w * h)
            for p in inside { m[p] = true }
            sharp[id] = m
        }
        for id in Array(sharp.keys) { sharp[id] = copy.closed(sharp[id]!, max(2, w / 300)) }
        // Rigging groups instead of 1-2 px layers
        let faceArea = max(1, copy.part.filter { $0 == 3 }.count)
        if copy.part.filter({ $0 == 0 }).count < faceArea / 20 {
            names[8] = "Hair"
            for p in 0..<(w * h) where copy.part[p] == 0 { copy.part[p] = 8 }
        }
        let lama = try load("LaMa")                              // SAM is gone by now
        var parts: [PartLayer] = [], records = Data(), planes = Data()
        let tmp = FileManager.default.temporaryDirectory
        for id in 0..<names.count where (id != 9 || copy.part.contains(9)) && !(id == 5 && !dropped.isEmpty) && !(id == 7 && ovals[7] == nil && names[6] != "Eyes") {
            var layer = [UInt8](repeating: 0, count: w * h * 4)
            for p in 0..<(w * h) where copy.part[p] == id {
                for c in 0..<4 { layer[p * 4 + c] = copy.px[p * 4 + c] }
            }
            if [4, 5, 7].contains(id), let list = ovals[id] {
                layer = copy.lineArt(list)
            } else if let list = ovals[id] {            // feathered feature region, never left empty
                layer = [UInt8](repeating: 0, count: w * h * 4)
                var taken = 0
                for avoidHair in [true, false] where taken < 20 {
                    for o in list {
                        copy.each(o, 1.15) { p, d in
                            if avoidHair && (copy.part[p] == 0 || copy.part[p] == 8) { return }
                            if let m = sharp[id], !m[p] { return }
                            let a = copy.hard ? Int(copy.px[p * 4 + 3]) : Int(Double(copy.px[p * 4 + 3]) * min(1, (1.15 - d) / 0.3))
                            if a > 0 {
                                for c in 0..<3 { layer[p * 4 + c] = copy.px[p * 4 + c] }
                                layer[p * 4 + 3] = UInt8(a); taken += 1
                            }
                        }
                    }
                }
            }
            if id <= 3 {
                var raw = copy.hidden(id, ovals)
                if id == 3 { for o in dropped { copy.each(o, 1.3) { p, _ in raw[p] = false } } }
                if id <= 1 {          // body and back hair: only the strip hidden next to what is visible
                    let near = copy.dilate(copy.part.map { $0 == id }, steps: max(24, w / 24)) { copy.part[$0] > id }
                    for p in 0..<(w * h) where !near[p] { raw[p] = false }
                }
                let paste = copy.dilate(raw, steps: 3) { copy.part[$0] >= id }
                // LaMa must not see hair or outlines next to the hole, so its mask is 12-18 px wider
                var erase = copy.dilate(raw, steps: min(18, max(12, w / 110))) { copy.part[$0] >= 0 }
                if (0..<(w * h)).filter({ copy.part[$0] == id && !erase[$0] }).count < 200 { erase = paste }
                try copy.debugMask(raw, "\(id)-1-raw-mask"); try copy.debugMask(erase, "\(id)-2-dilated-mask")
                try copy.redraw(&layer, id: id, hole: paste, erase: erase, lama: lama)
            }
            for p in 0..<(w * h) where layer[p * 4 + 3] > 250 { covered[p] = true }
            copy.finish(&layer)
            var sides = [(names[id], layer)]
            if id == 6, let list = ovals[6] {
                sides = zip(list.sorted { $0.x < $1.x }, ["l", "r"]).flatMap { copy.eyeLayers($0.0, $0.1) }
            } else if id == 7, let face = copy.box([3]) {
                let mid = (face.0 + face.2) / 2
                var left = layer, right = layer
                for i in 0..<(w * h) { if i % w < mid { right[i * 4 + 3] = 0 } else { left[i * 4 + 3] = 0 } }
                // see-through style L/R rule: split only when nothing connects across the midline
                let joined = mid > 0 && mid < w && (0..<h).contains { layer[($0 * w + mid - 1) * 4 + 3] > 0 && layer[($0 * w + mid) * 4 + 3] > 0 }
                if !joined { sides = [("eyebrow-l", left), ("eyebrow-r", right)] }
            } else if id == 8 && cutStrands {
                sides = copy.strands(layer)
            }
            for (name, layer) in sides {
            let image = UIImage(cgImage: try makeImage(layer, w, h))
            let url = tmp.appendingPathComponent("\(name).png")
            try image.pngData()?.write(to: url)
            parts.append(PartLayer(name: name, image: UIImage(contentsOfFile: url.path) ?? image, url: url))
            // PSD layer record (full canvas, uncompressed)
            var x0 = w, y0 = h, x1 = 0, y1 = 0
            for i in 0..<(w * h) where layer[i * 4 + 3] > 0 {
                x0 = min(x0, i % w); x1 = max(x1, i % w + 1); y0 = min(y0, i / w); y1 = max(y1, i / w + 1)
            }
            if x1 == 0 { x0 = 0; y0 = 0; x1 = 1; y1 = 1 }
            let area = (x1 - x0) * (y1 - y0)
            for v in [y0, x0, y1, x1] { records.be32(v) }
            records.be16(4)
            for ch in [-1, 0, 1, 2] { records.be16(ch); records.be32(area + 2) }
            records.append(contentsOf: Array("8BIMnorm".utf8)); records.append(contentsOf: [255, 0, 0, 0])
            var label = [UInt8(name.utf8.count)] + Array(name.utf8)
            while label.count % 4 != 0 { label.append(0) }
            records.be32(8 + label.count); records.be32(0); records.be32(0); records.append(contentsOf: label)
            for c in [3, 0, 1, 2] { planes.be16(0); for y in y0..<y1 { for x in x0..<x1 { planes.append(layer[(y * w + x) * 4 + c]) } } }
            }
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
        let gaps = (0..<(w * h)).filter { copy.px[$0 * 4 + 3] > 250 && !covered[$0] }.count
        return (psd, parts, gaps)
    }
}

private extension Data {
    mutating func be16(_ v: Int) { append(UInt8((v >> 8) & 255)); append(UInt8(v & 255)) }
    mutating func be32(_ v: Int) { be16(v >> 16); be16(v) }
}

// MARK: - Screen
/// Whole-number nearest-neighbour enlargement so small sprites can be read without blurring.
private func nearestScaled(_ image: UIImage) -> UIImage {
    let w = image.size.width * image.scale, h = image.size.height * image.scale
    let k = max(1, (1024 / max(w, h, 1)).rounded(.down))
    let f = UIGraphicsImageRendererFormat(); f.scale = 1; f.opaque = false
    return UIGraphicsImageRenderer(size: CGSize(width: w * k, height: h * k), format: f).image { c in
        c.cgContext.interpolationQuality = .none
        image.draw(in: CGRect(x: 0, y: 0, width: w * k, height: h * k))
    }
}

struct PartsStudioView: View {
    var resume: UUID? = nil
    @State private var projectID = UUID()
    let onClose: () -> Void
    @State private var ready = ModelStore.installed
    @State private var ask = false
    @State private var pick: PhotosPickerItem?
    @State private var source: UIImage?
    @State private var parts: [PartLayer] = []
    @State private var psd: URL?
    @State private var status = ""
    @State private var busy = false
    @State private var sharpen = true
    @State private var pixelArt = false
    @State private var cutHair = false
    @State private var pruneWhiteOn = true
    @State private var importing = false
    @State private var backdrop = 0
    @State private var chosen: Set<UUID> = []
    @AppStorage("partsTier") private var tier = 0

    var body: some View {
        ZStack {
            AppBackdrop()
            ScrollView {
                VStack(spacing: 12) {
                    HStack {
                        Button(action: onClose) { Image(systemName: "chevron.left") }.disabled(busy)
                        Text("PARTS STUDIO").font(.system(size: 17, weight: .heavy)).tracking(1.5)
                        Spacer()
                        if ready { PhotosPicker("Choose image", selection: $pick, matching: .images).disabled(busy) }
                    }
                    Picker("Model quality", selection: $tier) {
                        Text("Small").tag(0); Text("Medium").tag(1); Text("Large").tag(2)
                    }
                    .pickerStyle(.segmented).disabled(busy)
                    .onChange(of: tier) { _ in ready = ModelStore.installed; status = "" }
                    if !ready {
                        Button("Download models") { ask = true }.buttonStyle(.bordered).disabled(busy)
                    } else {
                        if let s = source { Image(uiImage: s).resizable().scaledToFit().frame(maxHeight: 280) }
                        Toggle("Upscale small images first", isOn: $sharpen).disabled(busy || pixelArt)
                        Toggle("Pixel art (hard edges)", isOn: $pixelArt).disabled(busy)
                        Toggle("Cut hair strands", isOn: $cutHair).disabled(busy)
                        Toggle("Remove white edges and bubbles", isOn: $pruneWhiteOn).disabled(busy)
                        Button("Make Layers", action: make).buttonStyle(.bordered).disabled(source == nil || busy)
                    }
                    if busy { ProgressView() }
                    if !status.isEmpty { Text(status).font(.footnote).multilineTextAlignment(.center) }
                    if let f = psd {
                        ShareLink("Share layered PSD", item: f).buttonStyle(.bordered)
                        Button("Save Project", action: save).buttonStyle(.bordered)
                        ShareLink("Share debug PNGs", items: (try? FileManager.default.contentsOfDirectory(at: FileManager.default.temporaryDirectory.appendingPathComponent("parts-debug"), includingPropertiesForKeys: nil)) ?? [])
                    }
                    if !parts.isEmpty {
                        Picker("Preview backdrop", selection: $backdrop) {
                            Text("Checker").tag(0); Text("Light gray").tag(1); Text("White").tag(2); Text("Dark").tag(3)
                        }.pickerStyle(.segmented)
                    }
                    if parts.contains(where: { $0.name.hasPrefix("Hair strand") }) {
                        Button("Combine \(chosen.count) strands", action: combine).buttonStyle(.bordered).disabled(chosen.count < 2 || busy)
                        Text("Tap strands to select them.").font(.caption).foregroundColor(.gray)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 105))]) {
                        ForEach(parts) { p in
                            if p.name.hasPrefix("Hair strand") {
                                Button { if chosen.remove(p.id) == nil { chosen.insert(p.id) } } label: { tile(p) }
                            } else {
                                ShareLink(item: p.url) { tile(p) }
                            }
                        }
                    }
                }
                .padding(14)
            }
        }
        .foregroundColor(Color.primary).tint(.gray)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.zip]) { result in
            if case .success(let url) = result { importLayers(url) }
        }
        .onAppear { if let id = resume { restore(id) } else if !ready { ask = true } }
        .alert("Download Parts Studio?", isPresented: $ask) {
            Button("Proceed", action: download)
            Button("Cancel", role: .cancel) {}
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

    func restore(_ id: UUID) {
        projectID = id
        let dir = ProjectStore.folder(id)
        source = UIImage(contentsOfFile: dir.appendingPathComponent("source.png").path)
        psd = dir.appendingPathComponent("layers.psd")
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "png" && $0.lastPathComponent.contains("-") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        parts = files.compactMap { url in
            UIImage(contentsOfFile: url.path).map { PartLayer(name: String(url.deletingPathExtension().lastPathComponent.dropFirst(3)), image: $0, url: url) }
        }
    }

    func save() {
        guard let img = source, let file = psd else { return }
        do {
            try ProjectStore.saveParts(projectID, source: img, psd: file, layers: parts.map { ($0.name, $0.url) })
            status = "Project saved."
        } catch { status = error.localizedDescription }
    }

    private func tile(_ p: PartLayer) -> some View {
        VStack {
            Image(uiImage: p.image).resizable().scaledToFit().frame(height: 120)
                .background {                      // preview only: exported files stay transparent
                    if backdrop == 0 {
                        Canvas { c, size in
                            c.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
                            for y in 0...Int(size.height / 8) {
                                for x in 0...Int(size.width / 8) where (x + y) % 2 == 1 {
                                    c.fill(Path(CGRect(x: x * 8, y: y * 8, width: 8, height: 8)), with: .color(Color(white: 0.7)))
                                }
                            }
                        }.clipped()
                    } else {
                        Color(white: backdrop == 1 ? 0.75 : backdrop == 2 ? 1 : 0.14)
                    }
                }
            Text(p.name).font(.caption).lineLimit(1)
        }
        .padding(6).frame(maxWidth: .infinity)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary, lineWidth: chosen.contains(p.id) ? 2 : 0))
    }

    /// Loads the layer pictures from the decompose-psd download. File names give the order.
    func importLayers(_ zip: URL) {
        let scoped = zip.startAccessingSecurityScopedResource()
        defer { if scoped { zip.stopAccessingSecurityScopedResource() } }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try unzip(zip, to: dir)
            let files = ((FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }) ?? [])
                .filter { ["png", "webp"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            let list = files.compactMap { url in
                UIImage(contentsOfFile: url.path).map { PartLayer(name: String(url.deletingPathExtension().lastPathComponent.dropFirst(3)), image: $0, url: url) }
            }
            guard let first = list.first else { throw Failure("No layer pictures in that zip") }
            psd = try layeredPSD(list)
            parts = list; chosen = []; source = first.image; projectID = UUID(); save()
        } catch { status = error.localizedDescription }
    }

    func combine() {
        let picked = parts.filter { chosen.contains($0.id) }
        guard picked.count > 1, let first = picked.first, let at = parts.firstIndex(where: { $0.id == first.id }) else { return }
        let size = CGSize(width: first.image.size.width * first.image.scale, height: first.image.size.height * first.image.scale)
        let f = UIGraphicsImageRendererFormat(); f.scale = 1; f.opaque = false
        let merged = UIGraphicsImageRenderer(size: size, format: f).image { _ in
            for p in picked { p.image.draw(in: CGRect(origin: .zero, size: size)) }
        }
        let name = "Hair strand " + picked.map { String($0.name.dropFirst("Hair strand ".count)) }.joined(separator: "+")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).png")
        do {
            try merged.pngData()?.write(to: url)
            var list = parts
            list[at] = PartLayer(name: name, image: merged, url: url)
            let keep = list[at].id
            list.removeAll { p in chosen.contains(p.id) && p.id != keep }
            psd = try layeredPSD(list)
            parts = list; chosen = []
            projectID = UUID(); save()          // saved as a new project, the earlier one is kept
        } catch { status = error.localizedDescription }
    }

    private func layeredPSD(_ list: [PartLayer]) throws -> URL {
        guard let base = list.first?.image.cgImage else { throw Failure("No layers") }
        let w = base.width, h = base.height
        var records = Data(), planes = Data(), flat = [UInt8](repeating: 0, count: w * h * 4)
        for part in list {
            var px = [UInt8](repeating: 0, count: w * h * 4)
            px.withUnsafeMutableBytes { b in
                if let cg = part.image.cgImage, let c = CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    c.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
            }
            var x0 = w, y0 = h, x1 = 0, y1 = 0
            for i in 0..<(w * h) where px[i * 4 + 3] > 0 {
                let a = Int(px[i * 4 + 3])
                for c in 0..<3 { px[i * 4 + c] = UInt8(min(255, Int(px[i * 4 + c]) * 255 / a)) }
                for c in 0..<4 { flat[i * 4 + c] = px[i * 4 + c] }
                x0 = min(x0, i % w); x1 = max(x1, i % w + 1); y0 = min(y0, i / w); y1 = max(y1, i / w + 1)
            }
            if x1 == 0 { x0 = 0; y0 = 0; x1 = 1; y1 = 1 }
            let area = (x1 - x0) * (y1 - y0)
            for v in [y0, x0, y1, x1] { records.be32(v) }
            records.be16(4)
            for ch in [-1, 0, 1, 2] { records.be16(ch); records.be32(area + 2) }
            records.append(contentsOf: Array("8BIMnorm".utf8)); records.append(contentsOf: [255, 0, 0, 0])
            var label = [UInt8(min(255, part.name.utf8.count))] + Array(part.name.utf8.prefix(255))
            while label.count % 4 != 0 { label.append(0) }
            records.be32(8 + label.count); records.be32(0); records.be32(0); records.append(contentsOf: label)
            for c in [3, 0, 1, 2] {
                planes.be16(0)
                for y in y0..<y1 { for x in x0..<x1 { planes.append(px[(y * w + x) * 4 + c]) } }
            }
        }
        var info = Data()
        info.be16(-list.count); info.append(records); info.append(planes)
        if info.count % 2 != 0 { info.append(0) }
        var d = Data("8BPS".utf8)
        d.be16(1); d.append(Data(count: 6)); d.be16(4); d.be32(h); d.be32(w); d.be16(8); d.be16(3)
        d.be32(0); d.be32(0)
        d.be32(info.count + 8); d.be32(info.count); d.append(info); d.be32(0); d.be16(0)
        for c in 0..<4 { d.append(contentsOf: stride(from: c, to: flat.count, by: 4).map { flat[$0] }) }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("character-layers.psd")
        try d.write(to: out)
        return out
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
        busy = true; parts = []; psd = nil; status = "Upscaling, splitting and redrawing on your iPhone…"
        let pruneOn = pruneWhiteOn, strandCut = cutHair, pixel = pixelArt, up = sharpen && !pixelArt
        Task { @MainActor in
            do {
                let (file, layers, gaps, note) = try await Task.detached(priority: .userInitiated) { () -> (URL, [PartLayer], Int, String) in
                    var input = img, note = ""
                    if pixel { input = nearestScaled(img) }
                    if up { do { input = try upscale(img) } catch { note = " Upscaler failed: \(error.localizedDescription)" } }
                    var splitter = try Splitter(input)
                    splitter.hard = pixel
                    splitter.cutStrands = strandCut
                    splitter.prune = pruneOn
                    let (file, layers, gaps) = try splitter.run()
                    return (file, layers, gaps, note)
                }.value
                projectID = UUID(); psd = file; parts = layers; save(); status = "\(layers.count) layers, \(gaps) uncovered pixels.\(note)"
            } catch { status = error.localizedDescription }
            busy = false
        }
    }
}
