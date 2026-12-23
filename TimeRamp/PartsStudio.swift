import SwiftUI
import PhotosUI
import CoreML
import Vision
import CoreImage
import Compression
import os

private func unzip(_ url: URL, to dir: URL) throws {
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
    static let sizeText = "about 0.24 GB"
    static let models = [("Parts", "VioletXF/manga-character-parts-coreml"), ("LaMa", "singletonstudio/LaMa-CoreML")]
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
    let w: Int, h: Int
    var px: [UInt8]              // RGBA; alpha 0 = background
    var part: [Int] = []         // per pixel, -1 = background
    static let names = ["Back Hair", "Body and clothes", "Neck", "Face", "Mouth", "Nose", "Eyes", "Brows", "Front Hair"]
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
        let brows: [Oval] = [left, right].map { e -> Oval in (e.x, e.y - e.ry * 1.35, e.rx, max(fh * 0.055, e.ry * 0.45)) }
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
                    let soft = step == 0 && px[n * 4 + 3] > 0
                    for c in 0..<3 { layer[n * 4 + c] = soft ? px[n * 4 + c] : layer[p * 4 + c] }
                    if soft { layer[n * 4 + 3] = px[n * 4 + 3] / 3 }
                }
            }
            front = next
        }
    }

    /// LaMa repaints the hidden area, seeing only this part's own colours.
    func redraw(_ layer: inout [UInt8], id: Int, hole: [Bool], lama: MLModel) throws {
        var x0 = w, y0 = h, x1 = 0, y1 = 0, sum = [0, 0, 0], count = 0
        for p in 0..<(w * h) where part[p] == id || hole[p] {
            x0 = min(x0, p % w); x1 = max(x1, p % w); y0 = min(y0, p / w); y1 = max(y1, p / w)
            if part[p] == id && !hole[p] { for c in 0..<3 { sum[c] += Int(px[p * 4 + c]) }; count += 1 }
        }
        guard count > 0, hole.contains(true) else { return }
        let side = max(x1 - x0, y1 - y0) * 11 / 10 + 8
        let ox = (x0 + x1 - side) / 2, oy = (y0 + y1 - side) / 2
        var img = [UInt8](repeating: 255, count: 800 * 800 * 4), mask = [UInt8](repeating: 0, count: 800 * 800)
        for j in 0..<800 {
            for i in 0..<800 {
                let x = ox + i * side / 800, y = oy + j * side / 800, q = j * 800 + i
                let p = x >= 0 && y >= 0 && x < w && y < h ? y * w + x : -1
                for c in 0..<3 { img[q * 4 + c] = p >= 0 && part[p] == id && !hole[p] ? px[p * 4 + c] : UInt8(sum[c] / count) }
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

    func run() throws -> (URL, [PartLayer], Int) {
        var covered = [Bool](repeating: false, count: w * h)
        var copy = self
        let config = MLModelConfiguration(); config.computeUnits = .cpuAndGPU
        try copy.split(try MLModel(contentsOf: ModelStore.compiled("Parts"), configuration: config))
        let lama = try MLModel(contentsOf: ModelStore.compiled("LaMa"), configuration: config)
        let ovals = copy.features()
        var parts: [PartLayer] = [], records = Data(), planes = Data()
        let tmp = FileManager.default.temporaryDirectory
        for id in 0..<Splitter.names.count {
            var layer = [UInt8](repeating: 0, count: w * h * 4)
            for p in 0..<(w * h) where copy.part[p] == id {
                for c in 0..<4 { layer[p * 4 + c] = copy.px[p * 4 + c] }
            }
            if let list = ovals[id] {            // feathered feature region, never left empty
                layer = [UInt8](repeating: 0, count: w * h * 4)
                var taken = 0
                for avoidHair in [true, false] where taken < 20 {
                    for o in list {
                        copy.each(o, 1.15) { p, d in
                            if avoidHair && (copy.part[p] == 0 || copy.part[p] == 8) { return }
                            let a = Int(Double(copy.px[p * 4 + 3]) * min(1, (1.15 - d) / 0.3))
                            if a > 0 {
                                for c in 0..<3 { layer[p * 4 + c] = copy.px[p * 4 + c] }
                                layer[p * 4 + 3] = UInt8(a); taken += 1
                            }
                        }
                    }
                }
            }
            if id <= 3 { try copy.redraw(&layer, id: id, hole: copy.hidden(id, ovals), lama: lama) }
            for p in 0..<(w * h) where layer[p * 4 + 3] > 250 { covered[p] = true }
            copy.finish(&layer)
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
        let gaps = (0..<(w * h)).filter { copy.px[$0 * 4 + 3] > 250 && !covered[$0] }.count
        return (psd, parts, gaps)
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
    @State private var sharpen = true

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
                        Toggle("Upscale small images first", isOn: $sharpen).disabled(busy)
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
        busy = true; parts = []; psd = nil; status = "Upscaling, splitting and redrawing on your iPhone…"
        let up = sharpen
        Task { @MainActor in
            do {
                let (file, layers, gaps, note) = try await Task.detached(priority: .userInitiated) { () -> (URL, [PartLayer], Int, String) in
                    var input = img, note = ""
                    if up { do { input = try upscale(img) } catch { note = " Upscaler failed: \(error.localizedDescription)" } }
                    let (file, layers, gaps) = try Splitter(input).run()
                    return (file, layers, gaps, note)
                }.value
                psd = file; parts = layers; status = "\(layers.count) layers, \(gaps) uncovered pixels.\(note)"
            } catch { status = error.localizedDescription }
            busy = false
        }
    }
}
