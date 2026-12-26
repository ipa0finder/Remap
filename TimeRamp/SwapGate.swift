import CoreImage
import CoreVideo

/// Spots a brand-new drawing: parts of one frame that exist nowhere nearby in the other. Flow models ghost on these.
final class SwapGate {
    private let context = CIContext()
    private var cache: [Int64: Bool] = [:]

    func isRedraw(_ a: CVPixelBuffer, _ b: CVPixelBuffer, key: Int64) -> Bool {
        if let hit = cache[key] { return hit }
        let (x, w, h) = luma(a), (y, _, _) = luma(b)
        let result = w >= 8 && h >= 8 && x.count == y.count && max(missing(x, y, w, h), missing(y, x, w, h)) > 0.3
        cache[key] = result
        return result
    }

    private func luma(_ buffer: CVPixelBuffer) -> ([Int], Int, Int) {
        let image = CIImage(cvPixelBuffer: buffer)
        let k = 240 / max(image.extent.width, image.extent.height)
        let w = max(1, Int(image.extent.width * k)), h = max(1, Int(image.extent.height * k))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        context.render(image.transformed(by: CGAffineTransform(scaleX: k, y: k)), toBitmap: &px, rowBytes: w * 4,
                       bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        return ((0..<(w * h)).map { (Int(px[$0 * 4]) * 3 + Int(px[$0 * 4 + 1]) * 6 + Int(px[$0 * 4 + 2])) / 10 }, w, h)
    }

    /// Share of busy 8x8 blocks of `b` with no match within 8 px in `a`.
    private func missing(_ a: [Int], _ b: [Int], _ w: Int, _ h: Int) -> Double {
        var bad = 0, total = 0
        for by in stride(from: 0, through: h - 8, by: 8) {
            for bx in stride(from: 0, through: w - 8, by: 8) {
                var sum = 0, squares = 0, other = 0
                for j in 0..<8 {
                    for i in 0..<8 {
                        let p = (by + j) * w + bx + i
                        sum += b[p]; squares += b[p] * b[p]; other += a[p]
                    }
                }
                let flat = squares / 64 - (sum / 64) * (sum / 64) < 36
                if flat && abs(sum - other) < 12 * 64 { continue }
                total += 1
                var found = false
                search: for dy in -8...8 {
                    for dx in -8...8 {
                        var sad = 0
                        for j in 0..<8 {
                            let row = min(max(by + j + dy, 0), h - 1) * w
                            for i in 0..<8 { sad += abs(a[row + min(max(bx + i + dx, 0), w - 1)] - b[(by + j) * w + bx + i]) }
                        }
                        if sad <= 14 * 64 { found = true; break search }
                    }
                }
                if !found { bad += 1 }
            }
        }
        return total == 0 ? 0 : Double(bad) / Double(total)
    }
}
