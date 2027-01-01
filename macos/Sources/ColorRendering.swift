import SwiftUI

extension QColorRGB {
    init?(_ color: Color) {
        guard let sample = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        func byte(_ value: CGFloat) -> UInt8 { UInt8((min(1, max(0, value)) * 255).rounded()) }
        self.init(byte(sample.redComponent), byte(sample.greenComponent), byte(sample.blueComponent))
    }

    var color: Color { Color(.sRGB, red: Double(red)/255, green: Double(green)/255, blue: Double(blue)/255) }
}

// Hex stops in the exported CSS use sRGB interpolation. SwiftUI's default
// gradient interpolation can produce a different midpoint for saturated colors.
struct QColorGradientPreview: View {
    let start: QColorRGB
    let end: QColorRGB
    let angle: Double
    @Environment(\.displayScale) private var scale

    var body: some View {
        GeometryReader { proxy in
            if let image = bitmap(proxy.size) {
                Image(decorative: image, scale: scale)
                    .resizable()
                    .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
    }

    // Canvas can require Metal even for a Core Graphics draw pass. Render
    // directly into sRGB memory so the preview also works on virtual Macs.
    private func bitmap(_ size: CGSize) -> CGImage? {
        guard size.width > 0, size.height > 0, scale > 0 else { return nil }
        let pixelScale = min(scale, 4096 / max(size.width, size.height))
        let width = max(1, Int((size.width * pixelScale).rounded()))
        let height = max(1, Int((size.height * pixelScale).rounded()))
        let components = [start.red, start.green, start.blue, 255,
                          end.red, end.green, end.blue, 255].map { CGFloat($0) / 255 }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let gradient = CGGradient(colorSpace: space, colorComponents: components,
                                        locations: nil, count: 2),
              let graphics = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: space,
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let line = QColorRGB.endpoints(angle: angle, size: size)
        func point(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x * CGFloat(width), y: (1 - p.y) * CGFloat(height))
        }
        graphics.drawLinearGradient(gradient, start: point(line.start), end: point(line.end),
                                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        return graphics.makeImage()
    }
}

// Keep the canvas anchored to the viewport. Giving it the fractional size of a
// magnified crop would let SwiftUI round the origin separately from hit testing.
struct QColorImageTile: View {
    let image: CGImage
    let orientation: CGAffineTransform
    let viewport: QColorViewport

    var body: some View {
        Canvas { context, _ in
            context.withCGContext { graphics in
                graphics.interpolationQuality = viewport.physicalScale >= 1 ? .none : .high
                graphics.translateBy(x: viewport.frame.midX, y: viewport.frame.midY)
                graphics.scaleBy(x: viewport.scale, y: viewport.scale)
                graphics.concatenate(orientation)
                graphics.scaleBy(x: 1, y: -1)
                let w = CGFloat(image.width), h = CGFloat(image.height)
                graphics.draw(image, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
            }
        }
        .frame(width: viewport.canvas.width, height: viewport.canvas.height)
    }
}
