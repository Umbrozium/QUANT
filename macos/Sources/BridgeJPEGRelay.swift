import CoreGraphics
import CoreVideo
import Foundation

/// Owned by the serial camera processing queue. Each result is one Annex B
/// access unit; a reset or size change starts a new stream with an IDR.
final class BridgeJPEGRelay {
    private let encoder = BridgeMirrorEncoder()
    private var buffer: CVPixelBuffer?
    private var framesSinceKey = 0
    private var lastKey: DispatchTime?

    func reset() {
        encoder.reset()
        buffer = nil
        framesSinceKey = 0
        lastKey = nil
    }

    private enum Failure: Error { case dimensions, buffer, context }

    func encode(_ image: CGImage) throws -> Data {
        do {
            // H.264 requires even dimensions. Fit the entire picture into the
            // nearest smaller even size, including for portrait previews.
            guard (2...960).contains(image.width), (2...960).contains(image.height) else {
                throw Failure.dimensions
            }
            let width = image.width & ~1, height = image.height & ~1
            if buffer.map({ CVPixelBufferGetWidth($0) != width || CVPixelBufferGetHeight($0) != height }) ?? true {
                reset()
                let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
                var created: CVPixelBuffer?
                let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                                 attributes, &created)
                guard status == kCVReturnSuccess, let created else { throw Failure.buffer }
                buffer = created
            }
            guard let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
                throw Failure.buffer
            }
            do {
                defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                    space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
                else { throw Failure.context }
                context.interpolationQuality = .medium
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            let now = DispatchTime.now()
            let forceKey = lastKey == nil || framesSinceKey >= 23 ||
                now.uptimeNanoseconds - (lastKey?.uptimeNanoseconds ?? now.uptimeNanoseconds) >= 1_000_000_000
            let packet = try encoder.encode(buffer, forceKey: forceKey)
            if packet.key {
                lastKey = now
                framesSinceKey = 0
            } else {
                framesSinceKey += 1
            }
            return packet.data
        } catch {
            // Do not let a failed submission leave a predictive reference that
            // the receiver never saw. The next valid image will be an IDR.
            reset()
            throw error
        }
    }
}
