import CoreGraphics
import Foundation

/// The shared Rust encoder returns a width followed by one ASCII bit per
/// module, row by row. Keep the four-module quiet zone at every display scale.
struct QRCodeImage {
    let image: CGImage
    let modules: Int
    static let maxBytes = 5596
    private static let arguments = ["--qr-modules"]

    static func pairing(_ address: String) -> CGImage? {
        guard address.utf8.count <= maxBytes else { return nil }
        return try? raster(Q.engineRequestOnWorker(arguments, input: Data(address.utf8)), pairing: true).image
    }

    static func render(_ input: String, pairing: Bool = false) async throws -> QRCodeImage {
        guard input.utf8.count <= maxBytes else { throw tooLong }
        let reply = try await Q.run("quant-mac-engine", arguments, input: Data(input.utf8))
        try Task.checkCancellation()
        return try raster(reply, pairing: pairing)
    }

    private static var tooLong: QError { QError("This text is too long for one QR code. Try a shorter link or message.") }

    static func raster(_ reply: String, pairing: Bool) throws -> QRCodeImage {
        if reply == "null" { throw tooLong }
        let failure = QError("Could not render the QR code.")
        let parts = reply.split(separator: "\n", maxSplits: 1)
        guard parts.count == 2, let width = Int(parts[0]), (21...177).contains(width), width % 4 == 1,
              parts[1].utf8.count == width * width else { throw failure }
        let margin = 4
        let modules = width + 2 * margin
        // One-pixel steps for PNGs, even steps for pairing at 2× scale.
        let step = pairing ? 2 : 1
        let scale = max(1, (pairing ? 396 : 1024) / modules / step) * step
        let size = modules * scale
        // A direct expansion avoids resampling at Core Graphics tile boundaries.
        var pixels = Data(repeating: 255, count: size * size)
        for (index, bit) in parts[1].utf8.enumerated() {
            if bit == 48 { continue }
            guard bit == 49 else { throw failure }
            let x = (margin + index % width) * scale
            let y = (margin + index / width) * scale
            for row in y..<(y + scale) {
                let start = row * size + x
                pixels.resetBytes(in: start..<(start + scale))
            }
        }
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 8,
                                  bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw failure }
        return QRCodeImage(image: image, modules: modules)
    }
}
