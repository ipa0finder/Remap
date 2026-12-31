import CoreImage
import CoreVideo

/// Runs RIFE with the long side capped at 1280 px (full 1080p can exceed iOS memory), then scales the result back.
private let workContext = CIContext(options: [.cacheIntermediates: false])

extension RIFEInterpolator {
    func interpolateScaled(from a: CVPixelBuffer, to b: CVPixelBuffer, t: Float, output: CVPixelBuffer) throws {
        let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
        let k = 1280 / CGFloat(max(w, h))
        if k >= 1 { try interpolate(from: a, to: b, t: t, output: output); return }
        try autoreleasepool {
            func buffer() throws -> CVPixelBuffer {
                var made: CVPixelBuffer?
                CVPixelBufferCreate(nil, Int(CGFloat(w) * k) & ~1, Int(CGFloat(h) * k) & ~1, CVPixelBufferGetPixelFormatType(a),
                                    [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
                guard let out = made else { throw CocoaError(.featureUnsupported) }
                return out
            }
            func resize(_ from: CVPixelBuffer, into to: CVPixelBuffer) {
                let sx = CGFloat(CVPixelBufferGetWidth(to)) / CGFloat(CVPixelBufferGetWidth(from))
                let sy = CGFloat(CVPixelBufferGetHeight(to)) / CGFloat(CVPixelBufferGetHeight(from))
                workContext.render(CIImage(cvPixelBuffer: from).transformed(by: CGAffineTransform(scaleX: sx, y: sy)), to: to)
            }
            let x = try buffer(), y = try buffer(), z = try buffer()
            resize(a, into: x); resize(b, into: y)
            try interpolate(from: x, to: y, t: t, output: z)
            resize(z, into: output)
        }
    }
}
