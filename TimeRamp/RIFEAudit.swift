import Foundation
import CryptoKit
import CoreImage
import CoreVideo

enum RIFEIntegrity {
    /// Checks the bundled 4.25 files against the sizes and hashes the build recorded.
    static func verify() throws {
        func fail(_ m: String) -> NSError { NSError(domain: "RIFE", code: 1, userInfo: [NSLocalizedDescriptionKey: "RIFE 4.25 integrity check failed: \(m)"]) }
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("Models/rife-v4.25"),
              let manifest = try? String(contentsOf: dir.appendingPathComponent("manifest.txt"), encoding: .utf8) else { throw fail("no manifest") }
        let rows = manifest.split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
        guard rows.count == 2 else { throw fail("bad manifest") }
        for row in rows where row.count == 3 {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(row[2]), options: .mappedIfSafe) else { throw fail("missing \(row[2])") }
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard data.count == Int(row[0]), hash == row[1] else { throw fail("\(row[2]) changed") }
        }
    }
}

enum CutAudit {
    static var folder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("cut-audit") }
    static var files: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    static func reset() {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    static func save(_ buffer: CVPixelBuffer, name: String, context: CIContext) {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        try? context.writePNGRepresentation(of: CIImage(cvPixelBuffer: buffer), to: folder.appendingPathComponent(name + ".png"), format: .RGBA8, colorSpace: space)
    }
}
