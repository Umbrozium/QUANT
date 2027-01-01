import CoreImage
import Darwin
import ImageIO
import Foundation
import UniformTypeIdentifiers
import Vision

// Renderer operations also register their routes. Exhaustive dispatch below
// makes a newly registered operation require an implementation.
enum PictureOperation: String, CaseIterable {
    case rotate, cutout, convert, resize, crop, effects, blur, jpeg, pixel, sharpen, avatar, border
}

extension MacTool {
    var pictureOperation: PictureOperation? {
        guard category == "images", type == "file" else { return nil }
        return PictureOperation(rawValue: id)
    }

    func acceptsPictureOption(_ option: String) -> Bool {
        guard let pictureOperation else { return false }
        return accepts(option) && (pictureOperation != .resize || Int(option) != nil)
    }
}

struct PictureRevision: Equatable {
    let size: Int
    let modified: Date?
    let fileID: UInt64?

    init(_ url: URL) throws {
        guard url.isFileURL else { throw QError("Choose a local image file.") }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        modified = attributes[.modificationDate] as? Date
        fileID = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    func verify(_ url: URL) throws {
        guard try self == PictureRevision(url) else {
            throw QError("The original image changed. Choose it again to refresh the preview.")
        }
    }
}

struct PictureAsset {
    let thumbnail: CGImage
    let width: Int
    let height: Int
    let byteCount: Int
    let format: String
    let hasAlpha: Bool
    let color: String
    let depth: Int?
    let frames: Int
    let revision: PictureRevision?

    var dimensions: String { "\(width) × \(height) px" }
    var fileSize: String { ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file) }
    // Both thumbnails use the same top-left origin after EXIF orientation.
    private var detailWidth: Int { min(192, width) }
    private var detailHeight: Int { min(128, height) }
    var canMagnify: Bool { width > detailWidth || height > detailHeight }

    func detailRegion(at focus: CGPoint) -> CGRect {
        let x = Int(max(0, min(1, focus.x)) * CGFloat(width))
        let y = Int(max(0, min(1, focus.y)) * CGFloat(height))
        return CGRect(x: max(0, min(width - detailWidth, x - detailWidth / 2)),
                      y: max(0, min(height - detailHeight, y - detailHeight / 2)),
                      width: detailWidth, height: detailHeight)
    }

    /// Move half a viewport. Start from the visible center even after a click in a corner.
    func movedFocus(from focus: CGPoint, x: Int, y: Int) -> CGPoint? {
        let area = detailRegion(at: focus)
        // Aim at pixel centers so reversing a step cannot round into a neighboring pixel.
        let tx = floor(area.midX + CGFloat(x) * area.width / 2) + 0.5
        let ty = floor(area.midY + CGFloat(y) * area.height / 2) + 0.5
        let point = CGPoint(x: min(1, max(0, tx / CGFloat(width))), y: min(1, max(0, ty / CGFloat(height))))
        return detailRegion(at: point) == area ? nil : point
    }

    var ratio: String {
        var a = width, b = height
        while b != 0 { (a, b) = (b, a % b) }
        return "\(width / a):\(height / a)"
    }

    var details: [(name: String, value: String)] {
        let pixels = Double(width * height) / 1_000_000
        let resolution = String(format: "%.2f MP", locale: Locale.current, max(0.01, pixels))
        var rows = [
            (String(localized: "Dimensions"), dimensions), (String(localized: "Aspect ratio"), ratio),
            (String(localized: "Megapixels"), pixels < 0.01 ? "< " + resolution : resolution),
            (String(localized: "Format"), format), (String(localized: "File size"), fileSize),
            (String(localized: "Alpha channel"), hasAlpha ? String(localized: "Yes") : String(localized: "No")), (String(localized: "Color space"), color)
        ]
        if let depth { rows.append((String(localized: "Bit depth"), String(localized: "\(depth) bits per channel"))) }
        if frames > 1 { rows.append((String(localized: "Frames"), "\(frames)")) }
        return rows
    }
}

struct PictureDraft {
    let preview: PictureAsset
    let bytes: Data
    let ext: String
    let source: PictureRevision

    func sizeChange(from original: PictureAsset) -> String? {
        guard original.byteCount > 0 else { return nil }
        let change = Double(bytes.count - original.byteCount) / Double(original.byteCount)
        if abs(change) < 0.0005 { return String(localized: "Similar size") }
        let percent = abs(change).formatted(.percent.precision(.fractionLength(1)))
        return change > 0 ? String(localized: "\(percent) larger") : String(localized: "\(percent) smaller")
    }
}

struct PictureDetail {
    let original: CGImage
    let preview: CGImage
}

/// Serialize full-resolution renders so quick option changes cannot stack large decodes.
actor PictureRenderer {
    private static let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let p3 = CGColorSpace(name: CGColorSpace.displayP3)!

    // Normalize to a known output profile rather than carrying arbitrary source metadata.
    private static func colorSpace(of image: CGImage) -> CGColorSpace {
        image.colorSpace?.isWideGamutRGB == true ? p3 : rgb
    }

    // Inversion and alpha compositing operate on encoded channels. Match the output
    // primaries before filtering so saturated P3 colors survive the operation.
    private lazy var standard = Self.makeContext(CGColorSpace.extendedSRGB)
    private lazy var wide = Self.makeContext(CGColorSpace.extendedDisplayP3)

    private static func makeContext(_ name: CFString) -> CIContext {
        CIContext(options: [.workingColorSpace: CGColorSpace(name: name)!, .cacheIntermediates: false])
    }

    private func context(for space: CGColorSpace) -> CIContext {
        space.name == CGColorSpace.displayP3 ? wide : standard
    }

    private let temporaryDirectory: URL

    init(temporaryDirectory: URL = QOwnerAccess.temporaryRoot) {
        self.temporaryDirectory = temporaryDirectory
    }

    private struct Input {
        let source: CGImageSource
        let properties: [CFString: Any]
        let orientation: CGImagePropertyOrientation
        let format: String
        let width: Int
        let height: Int

        init(_ source: CGImageSource?, formatOverride: String? = nil) throws {
            guard let source, CGImageSourceGetCount(source) > 0,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = properties[kCGImagePropertyPixelWidth] as? Int,
                  let h = properties[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 else {
                throw QError("Could not read the image. Choose a supported image file.")
            }
            guard w <= 400_000_000 / h else { throw QError("Choose an image up to 400 megapixels.") }
            let raw = (properties[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
            self.source = source
            self.properties = properties
            let ext = (CGImageSourceGetType(source) as String?).flatMap { UTType($0)?.preferredFilenameExtension }
            format = formatOverride ?? ext?.uppercased() ?? String(localized: "Image")
            orientation = CGImagePropertyOrientation(rawValue: raw) ?? .up
            let swapped = orientation.rawValue >= 5
            width = swapped ? h : w
            height = swapped ? w : h
        }

        func inspect(bytes: Int, revision: PictureRevision? = nil) throws -> PictureAsset {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 900,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw QError("Could not make a preview of this image.")
            }
            let color = properties[kCGImagePropertyProfileName] as? String
                ?? properties[kCGImagePropertyColorModel] as? String ?? String(localized: "Unknown")
            let alpha = properties[kCGImagePropertyHasAlpha] as? Bool
                ?? [.first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly].contains(thumb.alphaInfo)
            return PictureAsset(thumbnail: thumb, width: width, height: height, byteCount: bytes,
                                format: format, hasAlpha: alpha, color: color,
                                depth: properties[kCGImagePropertyDepth] as? Int, frames: CGImageSourceGetCount(source),
                                revision: revision)
        }

        func firstFrame() throws -> CGImage {
            try PictureRenderer.checkEditingSize(width, height)
            guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw QError("Could not decode the first frame of the image.")
            }
            return image
        }

        // Premultiplying an 8-bit channel by alpha 1/255 leaves just two possible values.
        // Re-encode the decoded pixels directly when no orientation or profile change is due.
        func canCopySamples(_ image: CGImage, to ext: String) -> Bool {
            guard format == "PNG" || format == "WEBP", orientation == .up, CGImageSourceGetCount(source) == 1,
                  image.bitsPerComponent == 8, let name = image.colorSpace?.name else { return false }
            // The lossless WebP encoder drops ICC profiles. Convert wide gamut to sRGB first.
            if ext == "webp" { return name == CGColorSpace.sRGB }
            return ext == "png" && (name == CGColorSpace.sRGB || name == CGColorSpace.displayP3)
        }

        func editingImage(_ image: CGImage, downsampling: Bool) throws -> (CIImage, CGColorSpace) {
            let space = PictureRenderer.colorSpace(of: image)
            let oriented: CIImage
            if !downsampling, CGImageSourceGetType(source) as String? == UTType.jpeg.identifier {
                // Use the same RGB conversion as ImageIO display. Sending compressed JPEG
                // directly to Core Image can shift chroma at edges even in lossless operations.
                let w = image.width, h = image.height
                var bytes = Data(count: w * h * 4)
                try bytes.withUnsafeMutableBytes { buffer in
                    guard let context = CGContext(data: buffer.baseAddress, width: w, height: h,
                                                  bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                        throw QError("Could not prepare the JPEG for editing.")
                    }
                    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
                oriented = CIImage(bitmapData: bytes, bytesPerRow: w * 4, size: CGSize(width: w, height: h),
                                   format: .RGBA8, colorSpace: space).oriented(orientation)
            } else {
                oriented = CIImage(cgImage: image).oriented(orientation)
            }
            return (oriented.transformed(by: .init(translationX: -oriented.extent.minX, y: -oriented.extent.minY)), space)
        }
    }

    // Reserve room for both the source and the result, including a border on a very thin image.
    private static func checkEditingSize(_ width: Int, _ height: Int) throws {
        guard width > 0, height > 0, width <= 400_000_000 / height,
              UInt64(width * height) * 32 <= ProcessInfo.processInfo.physicalMemory / 2 else {
            throw QError("This image needs more memory than is available for editing. Choose a smaller image.")
        }
    }

    // Check container boundaries before ImageIO decodes a possibly truncated image.
    // These checks allow metadata and trailing data and do not validate compressed pixels.
    private static func hasPNGImageEnd(_ data: Data) -> Bool {
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { return false }
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            func word(_ i: Int) -> UInt32 {
                UInt32(bytes[i]) << 24 | UInt32(bytes[i + 1]) << 16 |
                    UInt32(bytes[i + 2]) << 8 | UInt32(bytes[i + 3])
            }
            var offset = 8
            var hasImageData = false
            while bytes.count - offset >= 12 {
                let length = Int(word(offset))
                guard length <= 0x7fff_ffff, length <= bytes.count - offset - 12 else { return false }
                let type = word(offset + 4)
                if type == 0x4944_4154 { hasImageData = true } // IDAT
                if type == 0x4945_4e44 { // IEND
                    return hasImageData && length == 0 && word(offset + 8) == 0xae42_6082
                }
                offset += length + 12
            }
            return false
        }
    }

    private static func hasJPEGImageEnd(_ data: Data) -> Bool {
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard bytes.count >= 4, bytes[0] == 0xff, bytes[1] == 0xd8,
                  let base = bytes.baseAddress else { return false }
            var offset = 2
            var inScan = false
            var hasScan = false
            while offset < bytes.count {
                if inScan {
                    // Entropy data may contain stuffed FF bytes and restart markers.
                    guard let next = memchr(base.advanced(by: offset), 0xff, bytes.count - offset) else { return false }
                    offset = base.distance(to: UnsafeRawPointer(next))
                }
                guard offset < bytes.count, bytes[offset] == 0xff else { return false }
                repeat { offset += 1 } while offset < bytes.count && bytes[offset] == 0xff
                guard offset < bytes.count else { return false }
                let marker = bytes[offset]
                offset += 1
                if inScan && (marker == 0 || (0xd0...0xd7).contains(marker)) { continue }
                if marker == 0xd9 { return hasScan } // EOI in the main image
                if marker == 0 || marker == 0xd8 || (0xd0...0xd7).contains(marker) { return false }
                if marker == 0x01 { continue } // TEM has no length
                guard bytes.count - offset >= 2 else { return false }
                let length = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
                guard length >= 2, length <= bytes.count - offset else { return false }
                offset += length
                if marker == 0xda { // SOS, including later scans in progressive JPEGs
                    hasScan = true
                    inScan = true
                } else {
                    // DNL may occur inside a scan.
                    inScan = inScan && marker == 0xdc
                }
            }
            return false
        }
    }

    private func read(_ url: URL) async throws -> Input {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw QError("Choose a local image file.")
        }
        let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        let type = source.flatMap { CGImageSourceGetType($0) as String? }
        // ImageIO can report a partial scan as complete and fill missing rows with blank pixels.
        if type == UTType.png.identifier || type == UTType.jpeg.identifier {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let complete = type == UTType.png.identifier
                ? Self.hasPNGImageEnd(data)
                : Self.hasJPEGImageEnd(data)
            guard complete else {
                throw QError("The image file is incomplete. Choose an intact copy.")
            }
        }
        do {
            return try Input(source)
        } catch {
            // Some macOS decoders return no dimensions for valid 16,384 px lossless WebP images.
            guard type == UTType.webP.identifier, let source,
                  (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyPixelWidth] == nil
            else { throw error }
            let directory = try QOwnerAccess.makeScratch(in: temporaryDirectory)
            defer { try? FileManager.default.removeItem(at: directory) }
            let file = try await QEngine.export("convert", source: url, option: "png", in: directory)[0]
            let png = try Data(contentsOf: file)
            return try Input(CGImageSourceCreateWithData(png as CFData, nil), formatOverride: "WEBP")
        }
    }

    func inspect(_ url: URL) async throws -> PictureAsset {
        try Task.checkCancellation()
        let revision = try PictureRevision(url)
        let input = try await read(url)
        return try autoreleasepool { try input.inspect(bytes: revision.size, revision: revision) }
    }

    func render(_ url: URL, tool: String, option: String, matching expected: PictureRevision? = nil) async throws -> PictureDraft {
        try Task.checkCancellation()
        guard let settings = ToolCatalog.tool(tool), let operation = settings.pictureOperation else {
            throw QError("This image operation is unavailable.")
        }
        guard settings.acceptsPictureOption(option) else { throw QError("Choose a valid setting.") }
        let ext = operation == .convert ? option : (operation == .jpeg ? "jpg" : "png")
        let revision = try expected ?? PictureRevision(url)
        if expected != nil { try revision.verify(url) }
        let input = try await read(url)
        let data = try autoreleasepool {
            if ext == "webp" && max(input.width, input.height) > 16_384 {
                throw QError("WebP supports a maximum width and height of 16,384 px. Resize the image first.")
            }
            if ext == "jpg" && max(input.width, input.height) > 65_535 {
                throw QError("JPEG supports a maximum width and height of 65,535 px. Resize the image first.")
            }
            let frame = try input.firstFrame()
            if operation == .convert && input.canCopySamples(frame, to: ext) {
                return try Self.write(frame, jpegQuality: nil)
            }
            let downsampling = operation == .avatar || (operation == .resize && (Int(option) ?? 0) < max(input.width, input.height))
            let (original, space) = try input.editingImage(frame, downsampling: downsampling)
            try Task.checkCancellation()
            // The WebP encoder receives sRGB pixels because it does not carry the ICC profile.
            let outputSpace = ext == "webp" ? Self.rgb : space
            defer { if Task.isCancelled { context(for: outputSpace).clearCaches() } }
            let output = try transform(original, operation: operation, option: option, space: space)
            try Task.checkCancellation()
            return try encode(output, jpeg: ext == "jpg", quality: operation == .jpeg ? (Double(option) ?? 75) / 100 : 0.92,
                              space: outputSpace)
        }
        try Task.checkCancellation()
        try revision.verify(url)
        if ext == "webp" { return try await webP(from: data, source: revision) }
        // Decode the actual export so JPEG quality, dimensions and file size match what the user saves.
        let preview = try Input(CGImageSourceCreateWithData(data as CFData, nil)).inspect(bytes: data.count)
        return PictureDraft(preview: preview, bytes: data, ext: ext, source: revision)
    }

    /// Compare the same display-oriented area of the source and the actual encoded result.
    /// Only the two small crops are retained after this optional inspection.
    func detail(_ url: URL, draft: PictureDraft, focus: CGPoint) async throws -> PictureDetail {
        try Task.checkCancellation()
        try draft.source.verify(url)
        let input = try await read(url)
        let output = try Input(CGImageSourceCreateWithData(draft.bytes as CFData, nil))
        guard input.width == output.width, input.height == output.height else {
            throw QError("The image size changed. Choose the file again to compare details.")
        }
        let region = draft.preview.detailRegion(at: focus)
        let w = Int(region.width), h = Int(region.height)
        func crop(_ source: Input) throws -> CGImage {
            try Task.checkCancellation()
            return try autoreleasepool {
                guard let full = CGImageSourceCreateImageAtIndex(source.source, 0, nil),
                      let target = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: Self.colorSpace(of: full), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                    throw QError("Could not load a close-up of this area.")
                }
                let frame = CGRect(x: 0, y: 0, width: full.width, height: full.height)
                let transform = CIImage.clear.cropped(to: frame).orientationTransform(for: source.orientation)
                target.translateBy(x: -region.minX, y: region.maxY - CGFloat(input.height))
                target.concatenate(transform)
                target.draw(full, in: frame)
                guard let image = target.makeImage() else {
                    throw QError("Could not load a close-up of this area.")
                }
                return image
            }
        }
        return try PictureDetail(original: crop(input), preview: crop(output))
    }

    func save(_ draft: PictureDraft, stem: String) throws -> URL {
        try Task.checkCancellation()
        return try Q.writeExport(draft.bytes, to: Q.uniqueOutput(stem, ext: draft.ext))
    }

    private func transform(_ image: CIImage, operation: PictureOperation, option: String, space: CGColorSpace) throws -> CIImage {
        let frame = image.extent
        let width = Int(frame.width), height = Int(frame.height)
        let amount = Int(option) ?? 0
        switch operation {
        case .rotate:
            let turns: [String: CGImagePropertyOrientation] = [
                "left": .left, "right": .right, "half": .down, "mirror": .upMirrored
            ]
            guard let orientation = turns[option] else { throw QError("Choose a rotation.") }
            return image.oriented(orientation)
        case .cutout:
            return try removeBackground(image)
        case .jpeg, .convert:
            return image
        case .resize:
            let scale = min(1, CGFloat(amount) / max(frame.width, frame.height))
            return scale == 1 ? image : resize(image, width: max(1, (frame.width * scale).rounded()),
                                               height: max(1, (frame.height * scale).rounded()))
        case .crop, .avatar:
            let ratios = ["square": (1, 1), "wide": (16, 9), "tall": (9, 16), "post": (4, 5)]
            let (a, b) = ratios[option] ?? (1, 1)
            let w = max(1, min(width, height * a / b)), h = max(1, min(height, width * b / a))
            let crop = CGRect(x: (width - w) / 2, y: (height - h + 1) / 2, width: w, height: h)
            let centered = image.cropped(to: crop).transformed(by: .init(translationX: -crop.minX, y: -crop.minY))
            if operation == .crop { return centered }
            let side = CGFloat(amount), radius = side / 2
            let square = resize(centered, width: side, height: side)
            guard let mask = CIFilter(name: "CIRadialGradient", parameters: [
                kCIInputCenterKey: CIVector(x: radius, y: radius),
                "inputRadius0": radius - 0.5, "inputRadius1": radius + 0.5,
                "inputColor0": CIColor.white, "inputColor1": CIColor.black
            ])?.outputImage else { throw QError("Could not create the circular mask.") }
            return masked(square, with: mask.cropped(to: square.extent))
        case .effects:
            switch option {
            case "negative": return image.applyingFilter("CIColorInvert")
            case "warm":
                return image.applyingFilter("CITemperatureAndTint", parameters: [
                    "inputNeutral": CIVector(x: 6500, y: 0),
                    "inputTargetNeutral": CIVector(x: 6000, y: 0)
                ]).applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.04])
            default: return image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
            }
        case .blur:
            return image.clampedToExtent().applyingGaussianBlur(sigma: Double(amount)).cropped(to: frame)
        case .pixel:
            return try pixelated(image, block: amount, space: space)
        case .sharpen:
            return image.clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: amount, kCIInputIntensityKey: 1
            ]).cropped(to: frame)
        case .border:
            let margin = CGFloat(amount)
            let background = CIImage(color: .white).cropped(to: frame.insetBy(dx: -margin, dy: -margin))
            return image.composited(over: background)
        }
    }

    /// Average premultiplied samples per tile. The last row or column can be shorter
    /// than the selected block size, including a one-pixel panorama.
    private func pixelated(_ image: CIImage, block: Int, space: CGColorSpace) throws -> CIImage {
        let width = Int(image.extent.width), height = Int(image.extent.height)
        let columns = (width + block - 1) / block, rows = (height + block - 1) / block
        // A 24 MP photo used to need another 96 MB just for the averaging pass.
        // Keep only whole block rows, targeting 4 MiB or one block row if larger.
        let batch = min(rows, max(1, 1_048_576 / (width * block)))
        var pixels = [SIMD4<UInt8>](repeating: .zero, count: width * min(height, batch * block))
        var grid = [SIMD4<UInt8>](repeating: .zero, count: columns * rows)
        let context = context(for: space)
        for start in stride(from: 0, to: rows, by: batch) {
            try Task.checkCancellation()
            let y0 = start * block
            let lines = min(height - y0, batch * block)
            // The bitmap begins at the top. Core Image regions start at the bottom.
            let region = CGRect(x: 0, y: height - y0 - lines, width: width, height: lines)
            pixels.withUnsafeMutableBytes { bytes in
                context.render(image, toBitmap: bytes.baseAddress!, rowBytes: width * 4,
                               bounds: region, format: .RGBA8, colorSpace: space)
            }
            for row in start..<min(start + batch, rows) {
                try Task.checkCancellation()
                let y = (row - start) * block
                let ys = y..<min(lines, y + block)
                for column in 0..<columns {
                    let xs = (column * block)..<min(width, (column + 1) * block)
                    var total = SIMD4<UInt32>.zero
                    for y in ys {
                        for x in xs { total &+= SIMD4<UInt32>(truncatingIfNeeded: pixels[y * width + x]) }
                    }
                    let count = UInt32(xs.count * ys.count)
                    grid[row * columns + column] = SIMD4<UInt8>(truncatingIfNeeded: (total &+ count / 2) / count)
                }
            }
        }
        let small = CIImage(bitmapData: grid.withUnsafeBytes { Data($0) }, bytesPerRow: columns * 4,
                            size: CGSize(width: columns, height: rows), format: .RGBA8, colorSpace: space)
        let scale = CGFloat(block)
        let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: 0, ty: CGFloat(height - rows * block))
        return small.samplingNearest().transformed(by: transform).cropped(to: image.extent)
    }

    private func resize(_ image: CIImage, width: CGFloat, height: CGFloat) -> CIImage {
        let sx = width / image.extent.width, sy = height / image.extent.height
        return image.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: sy, kCIInputAspectRatioKey: sx / sy
        ]).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private func masked(_ image: CIImage, with mask: CIImage) -> CIImage {
        image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.clear.cropped(to: image.extent),
            kCIInputMaskImageKey: mask
        ]).cropped(to: image.extent)
    }

    private func removeBackground(_ image: CIImage) throws -> CIImage {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(ciImage: image, options: [:])
        try handler.perform([request])
        try Task.checkCancellation()
        guard let result = request.results?.first, !result.allInstances.isEmpty else {
            throw QError("No foreground was detected. Try a photo with a distinct subject.")
        }
        let buffer = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
        return masked(image, with: CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()]))
    }

    private func encode(_ image: CIImage, jpeg: Bool, quality: Double, space: CGColorSpace) throws -> Data {
        let frame = image.extent
        try Self.checkEditingSize(Int(frame.width), Int(frame.height))
        let output = jpeg ? image.composited(over: CIImage(color: .white).cropped(to: frame)) : image
        let context = context(for: space)
        guard let rendered = context.createCGImage(output, from: frame, format: .RGBA8, colorSpace: space) else {
            throw QError("Could not render the image. Try a smaller image.")
        }
        return try Self.write(rendered, jpegQuality: jpeg ? quality : nil)
    }

    private static func write(_ rendered: CGImage, jpegQuality: Double?) throws -> Data {
        try Task.checkCancellation()
        let bytes = NSMutableData()
        let type = jpegQuality == nil ? UTType.png : UTType.jpeg
        guard let writer = CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil) else {
            throw QError("This image format cannot be written.")
        }
        let properties = jpegQuality.map { [kCGImageDestinationLossyCompressionQuality: $0] } ?? [:]
        CGImageDestinationAddImage(writer, rendered, properties as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw QError("Could not encode the image.") }
        return bytes as Data
    }

    /// The bundled encoder accepts PNG, including input normalized from HEIC and TIFF.
    private func webP(from png: Data, source: PictureRevision) async throws -> PictureDraft {
        let directory = try QOwnerAccess.makeScratch(in: temporaryDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("image.png")
        try png.write(to: input, options: .withoutOverwriting)
        let url = try await QEngine.export("convert", source: input, option: "webp", in: directory)[0]
        let data = try Data(contentsOf: url)
        let preview = try await read(url).inspect(bytes: data.count)
        return PictureDraft(preview: preview, bytes: data, ext: "webp", source: source)
    }
}
