import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// All numeric input, swatches, copied values and pixel samples refer to 8-bit sRGB.
struct QColorRGB: Equatable, Sendable {
    var red: UInt8
    var green: UInt8
    var blue: UInt8

    init(_ red: UInt8, _ green: UInt8, _ blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    init?(_ text: String) {
        guard text.utf8.count <= 128 else { return nil }
        var input = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hex = input.hasPrefix("#") ? input.dropFirst() : input[...]
        if (hex.count == 6 || hex.count == 3), hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
            let code = hex.count == 3 ? hex.map { "\($0)\($0)" }.joined() : String(hex)
            guard let value = UInt32(code, radix: 16) else { return nil }
            self.init(UInt8(value >> 16), UInt8((value >> 8) & 255), UInt8(value & 255))
            return
        }
        if input.hasPrefix("rgb("), input.hasSuffix(")") {
            input = String(input.dropFirst(4).dropLast())
        }
        let parts = input.contains(",")
            ? input.split(separator: ",", omittingEmptySubsequences: false)
            : input.split(whereSeparator: \.isWhitespace)
        let components = parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard components.count == 3,
              components.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let r = UInt8(components[0]), let g = UInt8(components[1]), let b = UInt8(components[2])
        else { return nil }
        self.init(r, g, b)
    }

    var hex: String { String(format: "#%02X%02X%02X", red, green, blue) }
    var rgb: String { "rgb(\(red), \(green), \(blue))" }

    var luminance: Double {
        func linear(_ byte: UInt8) -> Double {
            let value = Double(byte)/255
            return value <= 0.04045 ? value/12.92 : pow((value + 0.055)/1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    func contrast(with other: Self) -> Double {
        let a = luminance, b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// Pick the higher-contrast foreground for labels printed on a swatch.
    var labelInk: Self {
        let white = Self(255, 255, 255), black = Self(0, 0, 0)
        return contrast(with: white) > contrast(with: black) ? white : black
    }

    var shades: [Self] {
        (-5...5).map { step in
            func mix(_ component: UInt8) -> UInt8 {
                let target = step < 0 ? 0 : 255
                let value = Int(component) * (6 - abs(step)) + target * abs(step)
                // Match QUANT's original conversion to an 8-bit channel, which
                // drops the fractional part after mixing each sixth.
                return UInt8(value / 6)
            }
            return Self(mix(red), mix(green), mix(blue))
        }
    }

    // CSS angles run clockwise from the top. Project the box's corners onto the gradient axis.
    static func endpoints(angle: Double, size: CGSize) -> (start: CGPoint, end: CGPoint) {
        let radians = angle * .pi / 180
        let dx = CGFloat(sin(radians)), dy = CGFloat(-cos(radians))
        let length = abs(dx) * size.width + abs(dy) * size.height
        let x = dx * length / (2 * max(size.width, 1))
        let y = dy * length / (2 * max(size.height, 1))
        return (CGPoint(x: 0.5 - x, y: 0.5 - y), CGPoint(x: 0.5 + x, y: 0.5 + y))
    }

    static func cssVariables(_ colors: [Self], name: String) -> String {
        let lines = colors.enumerated().map { "  --\(name)-\($0.offset + 1): \($0.element.hex);" }
        return ":root {\n" + lines.joined(separator: "\n") + "\n}"
    }
}

struct QColorPixel: Equatable, Sendable {
    let rgb: QColorRGB
    let alpha: UInt8

    var hexa: String { rgb.hex + String(format: "%02X", alpha) }
    func opacity(in locale: Locale) -> String {
        let digits = alpha == 0 || alpha == 255 ? 0 : 1
        return (Double(alpha) / 255).formatted(.percent.precision(.fractionLength(digits)).locale(locale))
    }
}

struct QColorContrast {
    let ratio: Double
    init(_ text: QColorRGB, _ background: QColorRGB) {
        ratio = text.contrast(with: background)
    }

    func passes(_ minimum: Double) -> Bool { ratio >= minimum }

    func display(in locale: Locale) -> String {
        formatted.replacingOccurrences(of: ".", with: locale.decimalSeparator ?? ".")
    }

    var formatted: String {
        // A failing 4.499888… must not be shown or copied as a passing 4.50.
        let rounded = (ratio * 100).rounded() / 100
        if [3, 4.5, 7].contains(rounded), ratio < rounded {
            return String(format: "%.4f : 1", (ratio * 10_000).rounded(.down) / 10_000)
        }
        return String(format: "%.2f : 1", ratio)
    }
}

/// One source for the strings shown in the panel, copied, and written to disk.
struct QColorOutput: Sendable {
    enum Format: String, Sendable { case css, txt }
    let name: String
    let values: [QColorRGB]
    let css: String
    var expression: String? = nil
    var copyCSS: String { expression ?? css }
    var hex: String { values.map(\.hex).joined(separator: "\n") }

    static func color(_ color: QColorRGB) -> Self {
        Self(name: "Color", values: [color], css: ":root {\n  --color: \(color.hex);\n}")
    }

    static func shades(_ color: QColorRGB) -> Self {
        let values = color.shades
        return Self(name: "Shades", values: values, css: QColorRGB.cssVariables(values, name: "shade"))
    }

    static func palette(_ values: [QColorRGB]) -> Self {
        Self(name: "Photo palette", values: values, css: QColorRGB.cssVariables(values, name: "palette"))
    }

    static func contrast(_ text: QColorRGB, _ background: QColorRGB) -> Self {
        let css = ".quant-text {\n  color: \(text.hex);\n  background-color: \(background.hex);\n}"
        return Self(name: "Contrast", values: [text, background], css: css)
    }

    static func gradient(_ start: QColorRGB, _ end: QColorRGB, angle: Int) -> Self {
        let expression = "linear-gradient(\(angle)deg, \(start.hex), \(end.hex))"
        let css = ".quant-gradient {\n  background: \(expression);\n}"
        return Self(name: "Gradient", values: [start, end], css: css, expression: expression)
    }

    func write(_ type: Format, to destination: URL? = nil) async throws -> URL {
        try Task.checkCancellation()
        let url = try destination ?? Q.uniqueOutput(name, ext: type.rawValue)
        let text = type == .css ? css : hex
        return try Q.writeExport(Data((text + "\n").utf8), to: url)
    }
}

struct QColorPhoto: Sendable {
    let image: CGImage
    let orientation: CGAffineTransform
    let width: Int
    let height: Int
    let palette: [QColorRGB]
    private let pixels: Data?

    // Replacing a large photo while it is still decoding must not start a second
    // full-resolution allocation before the cancelled read releases its buffers.
    private actor Decoder {
        static let shared = Decoder()

        func read(_ url: URL, paletteOnly: Bool) throws -> QColorPhoto {
            try Task.checkCancellation()
            return try autoreleasepool { try QColorPhoto(url, paletteOnly: paletteOnly) }
        }
    }

    static func read(_ url: URL, paletteOnly: Bool) async throws -> Self {
        try await Decoder.shared.read(url, paletteOnly: paletteOnly)
    }

    private init(_ url: URL, paletteOnly: Bool) throws {
        guard url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0
        else { throw QError("Could not read the image. Choose a local photo in a supported format.") }
        guard w <= 400_000_000 / h else { throw QError("Choose an image up to 400 megapixels.") }
        if CGImageSourceGetType(source) as String? == UTType.png.identifier {
            try Self.checkPNGEnd(url)
        }

        let exif = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let rotated = (5...8).contains(exif)
        width = rotated ? h : w
        height = rotated ? w : h
        // The histogram reads the original pixels. An interpolated thumbnail can turn
        // red and blue pixels purple or round translucent colors into adjacent bins.
        let options = [kCGImageSourceShouldCache: paletteOnly, kCGImageSourceShouldCacheImmediately: paletteOnly]
        guard let decoded = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary),
              decoded.width == w, decoded.height == h else {
            throw QError("The image could not be decoded at its expected size.")
        }
        try Task.checkCancellation()
        if paletteOnly {
            orientation = .identity
            palette = try Self.dominantColors(decoded)
            pixels = nil
            try Task.checkCancellation()
            guard let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: min(1200, max(w, h)),
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary) else { throw QError("Could not prepare the photo for display.") }
            image = preview
        } else {
            switch exif {
            case 2: orientation = CGAffineTransform(scaleX: -1, y: 1)
            case 3: orientation = CGAffineTransform(scaleX: -1, y: -1)
            case 4: orientation = CGAffineTransform(scaleX: 1, y: -1)
            case 5: orientation = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
            case 6: orientation = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
            case 7: orientation = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: 0, ty: 0)
            case 8: orientation = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)
            default: orientation = .identity
            }
            let rgba = try Self.rgba(decoded)
            // Share one immutable sRGB buffer between display and sampling.
            guard let provider = CGDataProvider(data: rgba as CFData),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let bitmap = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                                       bytesPerRow: w * 4, space: space, bitmapInfo: Self.flags, provider: provider,
                                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw QError("Could not prepare the photo for display.") }
            image = bitmap
            pixels = rgba
            palette = []
        }
        guard CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw QError("The image is incomplete or damaged. Choose a complete original file.")
        }
        try Task.checkCancellation()
    }

    // ImageIO can report a truncated PNG as complete while filling its missing
    // rows with black. Verify a complete IEND chunk without loading the file.
    private static func checkPNGEnd(_ url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        var offset: UInt64 = 8
        while offset + 12 <= length {
            try Task.checkCancellation()
            try file.seek(toOffset: offset)
            guard let header = try file.read(upToCount: 8), header.count == 8 else { break }
            let size = header.prefix(4).reduce(UInt64(0)) { $0 * 256 + UInt64($1) }
            if size == 0, header.suffix(4).elementsEqual("IEND".utf8) { return }
            offset += size + 12
        }
        throw QError("The PNG is incomplete. Choose a complete original file.")
    }

    private static let flags = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue).union(.byteOrder32Big)

    private static func rgba(_ decoded: CGImage) throws -> Data {
        // Request straight alpha. Drawing a PNG into a premultiplied context first would
        // discard hidden channels and round the RGB values of translucent pixels.
        let stride = decoded.width * 4
        let length = stride * decoded.height
        guard let storage = malloc(length) else {
            throw QError("Not enough memory to inspect this photo. Try a smaller image.")
        }
        var rgba = Data(bytesNoCopy: storage, count: length, deallocator: .free)
        let status = rgba.withUnsafeMutableBytes { bytes in
            var buffer = vImage_Buffer(data: bytes.baseAddress, height: vImagePixelCount(decoded.height),
                                       width: vImagePixelCount(decoded.width), rowBytes: stride)
            var format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: nil,
                                              bitmapInfo: flags, version: 0, decode: nil, renderingIntent: .defaultIntent)
            return vImageBuffer_InitWithCGImage(&buffer, &format, nil, decoded, vImage_Flags(kvImageNoAllocate))
        }
        guard status == kvImageNoError else { throw QError("Could not convert the photo to sRGB.") }
        try Task.checkCancellation()
        return rgba
    }

    // Group similar pixels into 8 × 8 × 8 bins, weighting each by visible coverage.
    private static func dominantColors(_ image: CGImage) throws -> [QColorRGB] {
        struct Bin {
            var weight = 0, red = 0, green = 0, blue = 0
            var color: QColorRGB {
                func mean(_ sum: Int) -> UInt8 { UInt8((sum + weight / 2) / weight) }
                return QColorRGB(mean(red), mean(green), mean(blue))
            }
        }
        var bins = Array(repeating: Bin(), count: 512)
        // Convert rows in strips to keep the extra sRGB working buffer small.
        let rows = max(1, 1_440_000 / image.width)
        for y in stride(from: 0, to: image.height, by: rows) {
            try Task.checkCancellation()
            let rect = CGRect(x: 0, y: y, width: image.width, height: min(rows, image.height - y))
            guard let strip = image.cropping(to: rect) else { throw QError("Could not read the photo pixels.") }
            try rgba(strip).withUnsafeBytes { bytes in
                let values = bytes.bindMemory(to: UInt8.self)
                for i in stride(from: 0, to: values.count, by: 4) {
                    let alpha = Int(values[i + 3])
                    guard alpha > 15 else { continue }
                    let r = Int(values[i]), g = Int(values[i + 1]), b = Int(values[i + 2])
                    let key = (r >> 5) * 64 + (g >> 5) * 8 + (b >> 5)
                    bins[key].weight += alpha
                    bins[key].red += r * alpha
                    bins[key].green += g * alpha
                    bins[key].blue += b * alpha
                }
            }
        }
        let ranked = bins.filter { $0.weight > 0 }.sorted { $0.weight > $1.weight }
        guard ranked.count > 12 else { return ranked.map(\.color) }

        // A little noise around a bin boundary can put one hue in eight bins.
        // In a crowded palette, combine means within half a bin and rank again
        // by their total visible area. Keep smaller palettes intact.
        var groups = [Bin]()
        for bin in ranked {
            let color = bin.color
            var nearest: Int?
            var distance = 16 * 16
            for i in groups.indices {
                let other = groups[i].color
                let dr = Int(color.red) - Int(other.red)
                let dg = Int(color.green) - Int(other.green)
                let db = Int(color.blue) - Int(other.blue)
                let squared = dr * dr + dg * dg + db * db
                if squared < distance {
                    nearest = i
                    distance = squared
                }
            }
            if let i = nearest {
                groups[i].weight += bin.weight
                groups[i].red += bin.red
                groups[i].green += bin.green
                groups[i].blue += bin.blue
            } else {
                groups.append(bin)
            }
        }
        return groups.sorted { $0.weight > $1.weight }.prefix(12).map(\.color)
    }

    // The full-size decoder keeps the original row order. Map the displayed coordinates
    // back to the file for both the magnified crop and its sample.
    private func raw(_ x: Int, _ y: Int) -> (x: Int, y: Int) {
        let centered = CGPoint(x: CGFloat(x) + 0.5 - CGFloat(width) / 2,
                               y: CGFloat(y) + 0.5 - CGFloat(height) / 2)
        let point = centered.applying(orientation.inverted())
        return (Int(point.x + CGFloat(image.width) / 2), Int(point.y + CGFloat(image.height) / 2))
    }

    func sample(x: Int, y: Int) -> QColorPixel? {
        guard let pixels, (0..<width).contains(x), (0..<height).contains(y) else { return nil }
        let p = raw(x, y)
        let i = (p.y * image.width + p.x) * 4
        return QColorPixel(rgb: QColorRGB(pixels[i], pixels[i + 1], pixels[i + 2]), alpha: pixels[i + 3])
    }

    func crop(_ rect: CGRect) -> CGImage? {
        let clipped = rect.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !clipped.isEmpty, pixels != nil else { return nil }
        if clipped.width == CGFloat(width), clipped.height == CGFloat(height) { return image }
        let a = raw(Int(clipped.minX), Int(clipped.minY))
        let b = raw(Int(clipped.maxX) - 1, Int(clipped.maxY) - 1)
        return image.cropping(to: CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                                         width: abs(a.x - b.x) + 1, height: abs(a.y - b.y) + 1))
    }
}

// Store one mapping for layout, cropping, hit testing and the selection marker.
// Even at high magnification only the visible rows and columns are passed to SwiftUI.
struct QColorViewport {
    let scale: CGFloat
    let fit: CGFloat
    let visible: CGRect
    let crop: CGRect
    let frame: CGRect
    let canvas: CGSize
    let displayScale: CGFloat
    var actualSize: CGFloat { 1 / displayScale }
    var minimum: CGFloat { min(fit, actualSize) }
    var maximum: CGFloat { max(fit, 48) }
    var physicalScale: CGFloat { scale * displayScale }

    init(image: CGSize, canvas: CGSize, zoom: CGFloat?, center: CGPoint?, displayScale: CGFloat = 1) {
        self.canvas = canvas
        self.displayScale = displayScale
        fit = min(max(1, canvas.width) / image.width, max(1, canvas.height) / image.height)
        let factor = max(min(fit, 1 / displayScale), min(max(48, fit), zoom ?? fit))
        scale = factor
        let w = min(image.width, canvas.width / factor), h = min(image.height, canvas.height / factor)
        let focus = center ?? CGPoint(x: image.width / 2, y: image.height / 2)
        let x = min(image.width - w, max(0, focus.x - w / 2))
        let y = min(image.height - h, max(0, focus.y - h / 2))
        visible = CGRect(x: x, y: y, width: w, height: h)
        crop = visible.integral.intersection(CGRect(origin: .zero, size: image))
        // The image and hit testing must agree on which side of a device-pixel
        // boundary a tap falls. Centering a source pixel can leave a half-pixel origin.
        func aligned(_ value: CGFloat, _ length: CGFloat, _ target: CGFloat) -> CGFloat {
            let physical = factor * displayScale
            guard physical >= 1 else { return value }
            // At fractional zoom a device-pixel center can lie exactly between
            // two source pixels. Resolve the tie to the right/bottom in both
            // Core Graphics and the coordinate calculation.
            let tieBreak: CGFloat = physical == physical.rounded() ? 0 : 1 / 2048
            // Do not let rounding leave a partially covered last row or column.
            let overhang = max(0, (length - target) * displayScale)
            let origin = max((value * displayScale).rounded(), -floor(overhang + tieBreak))
            return (origin - tieBreak) / displayScale
        }
        let width = crop.width * factor, height = crop.height * factor
        frame = CGRect(x: aligned((canvas.width - w * factor) / 2 + (crop.minX - x) * factor, width, canvas.width),
                       y: aligned((canvas.height - h * factor) / 2 + (crop.minY - y) * factor, height, canvas.height),
                       width: width, height: height)
    }

    func position(x: Int, y: Int) -> CGPoint {
        CGPoint(x: frame.minX + (CGFloat(x) + 0.5 - crop.minX) * scale,
                y: frame.minY + (CGFloat(y) + 0.5 - crop.minY) * scale)
    }

    func pixel(at point: CGPoint) -> (x: Int, y: Int)? {
        guard CGRect(origin: .zero, size: canvas).contains(point) else { return nil }
        func center(_ value: CGFloat) -> CGFloat {
            physicalScale >= 1 ? (floor(value * displayScale) + 0.5) / displayScale : value
        }
        let pixel = CGPoint(x: center(point.x), y: center(point.y))
        guard frame.contains(pixel) else { return nil }
        return (Int(crop.minX + (pixel.x - frame.minX) / scale),
                Int(crop.minY + (pixel.y - frame.minY) / scale))
    }

    func panned(by translation: CGSize) -> CGPoint {
        CGPoint(x: visible.midX - translation.width / scale, y: visible.midY - translation.height / scale)
    }
}
