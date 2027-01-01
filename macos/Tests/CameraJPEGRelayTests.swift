// Offline encoder/decoder round trip. No camera, browser or network is used.
import CoreGraphics
import CoreVideo
import Foundation

@main
private struct CameraJPEGRelayTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message) }
    }

    // The asymmetric quadrants expose rotation, reflection and channel swaps.
    private static func image(_ width: Int, _ height: Int, rotated: Bool = false) throws -> CGImage {
        let colors: [[UInt8]] = [[255, 255, 255, 255], [0, 0, 0, 255],
                                 [255, 0, 0, 255], [0, 255, 0, 255]]
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let quadrant = (y >= height / 2 ? 2 : 0) + (x >= width / 2 ? 1 : 0)
                let color = colors[(quadrant + (rotated ? 1 : 0)) % 4]
                let offset = (y * width + x) * 4
                for channel in 0..<4 { pixels[offset + channel] = color[channel] }
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw Failure("Could not create fixture image.")
        }
        return image
    }

    private static func keyFrame(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return false }
        for i in 0..<(bytes.count - 3) where bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
            if bytes[i + 3] & 31 == 5 { return true }
        }
        return false
    }

    private static func verify(_ buffer: CVPixelBuffer, width: Int, height: Int, rotated: Bool) throws {
        try check(CVPixelBufferGetWidth(buffer) == width && CVPixelBufferGetHeight(buffer) == height,
                  "Unexpected output dimensions.")
        try check(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                  "Expected NV12 output.")
        try check(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess, "Could not lock image.")
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self) else {
            throw Failure("Missing luma plane.")
        }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let ranges = [200...255, 0...45, 50...110, 120...200]
        for quadrant in 0..<4 {
            let x = width * (quadrant % 2 == 0 ? 1 : 3) / 4
            let y = height * (quadrant < 2 ? 1 : 3) / 4
            let luma = Int(base[y * stride + x])
            try check(ranges[(quadrant + (rotated ? 1 : 0)) % 4].contains(luma),
                      "Wrong quadrant \(quadrant) luma \(luma) at \(width)x\(height).")
        }
    }

    static func main() throws {
        let relay = BridgeJPEGRelay()
        let decoder = BridgeVideoDecoder()
        let landscape = try image(641, 361), changed = try image(641, 361, rotated: true)
        var sinceKey = 0, predictive = 0
        for index in 0..<27 {
            let rotated = index / 4 % 2 == 1
            let packet = try relay.encode(rotated ? changed : landscape)
            let key = keyFrame(packet)
            if index == 0 { try check(key, "First frame was not an IDR.") }
            if key { sinceKey = 0 } else { sinceKey += 1; predictive += 1 }
            try check(sinceKey < 24, "IDR interval exceeded 24 frames.")
            try verify(decoder.decode(packet, keyFrame: key), width: 640, height: 360, rotated: rotated)
        }
        try check(predictive > 0, "Encoder produced no predictive frames.")

        // A size change starts a fresh stream; odd portrait sizes fit without
        // upscaling or rotating the source.
        let portrait = try image(321, 481)
        let portraitPacket = try relay.encode(portrait)
        try check(keyFrame(portraitPacket), "Size change did not start with an IDR.")
        try verify(decoder.decode(portraitPacket, keyFrame: true), width: 320, height: 480, rotated: false)

        relay.reset()
        let restarted = try relay.encode(portrait)
        try check(keyFrame(restarted), "Reset did not start with an IDR.")
        try verify(decoder.decode(restarted, keyFrame: true), width: 320, height: 480, rotated: false)

        let invalid = try image(961, 2)
        var rejected = false
        do {
            _ = try relay.encode(invalid)
        } catch { rejected = true }
        try check(rejected, "Accepted an oversized image.")
        let recovered = try relay.encode(portrait)
        try check(keyFrame(recovered), "Failure did not reset the encoder.")
        try verify(decoder.decode(recovered, keyFrame: true), width: 320, height: 480, rotated: false)

        let maximum = try relay.encode(image(960, 540))
        try check(keyFrame(maximum), "Maximum size did not start with an IDR.")
        try verify(decoder.decode(maximum, keyFrame: true), width: 960, height: 540, rotated: false)
        print("Verified JPEG relay orientation, dimensions, cadence, reset and recovery.")
    }
}
