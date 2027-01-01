import CoreImage
import CoreVideo
import Foundation
import ImageIO

struct BridgeVideoPacket {
    let data: Data
    let fps: Int
    let session: UInt32
    let key: Bool
    let viewer: Bool
}

/// Serial, off-main worker for the camera pipe. Keep one decoded picture for
/// on-demand snapshots. Re-encode full resolution JPEG only for local viewers.
final class BridgeVideoReceiver {
    private let decoder = BridgeVideoDecoder()
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private var session: UInt32?
    private var latest: CVPixelBuffer?
    private var lastJPEG: String?
    private var failed = false

    func reset() {
        decoder.reset()
        latest = nil
        lastJPEG = nil
        session = nil
        failed = false
    }

    func receive(_ packet: BridgeVideoPacket, preview: (BridgeCameraFrame) -> Void, send: (String, String) -> Void) {
        if packet.session != session {
            reset()
            session = packet.session
        }
        guard !failed else { return }
        do {
            let buffer = try decoder.decode(packet.data, keyFrame: packet.key)
            latest = buffer
            lastJPEG = nil
            let source = CIImage(cvPixelBuffer: buffer)
            let scale = min(1, CGFloat(BridgeCameraFrame.maxPreviewEdge) / max(source.extent.width, source.extent.height))
            let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let image = context.createCGImage(scaled, from: scaled.extent.integral,
                                                    format: .BGRA8, colorSpace: colorSpace) else {
                throw QError("Could not display the camera frame.")
            }
            preview(BridgeCameraFrame(image: image, width: CVPixelBufferGetWidth(buffer),
                                      height: CVPixelBufferGetHeight(buffer), codec: .h264, fps: packet.fps))
            if packet.viewer { snapshot(packet.session, streaming: true, send: send) }
        } catch {
            failed = true
            latest = nil
            lastJPEG = nil
            send("videoError", String(packet.session))
        }
    }

    func snapshot(_ requested: UInt32, streaming: Bool = false, send: (String, String) -> Void) {
        guard session == requested, let latest else { return }
        // A still request can arrive just after this picture was sent to OBS.
        // Reuse it, and never inject a duplicate into the live stream.
        if lastJPEG == nil {
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            guard let jpeg = context.jpegRepresentation(of: CIImage(cvPixelBuffer: latest), colorSpace: colorSpace,
                                                        options: [quality: 0.81]) else { return }
            lastJPEG = "\(requested):" + jpeg.base64EncodedString()
        }
        if let lastJPEG { send(streaming ? "obsFrame" : "obsSnapshot", lastJPEG) }
    }
}
