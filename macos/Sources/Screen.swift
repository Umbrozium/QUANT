import AppKit
import CoreMedia
import CoreVideo
import ImageIO
import ScreenCaptureKit
import Translation
import UniformTypeIdentifiers

// Decode and recognize away from the UI thread. ImageIO applies camera orientation
// and bounds the working image without changing the saved screenshot bytes.
enum QScreenImage {
    // ImageIO can render part of a truncated PNG and still report success.
    // A PNG must end with the zero-length IEND chunk and its fixed CRC.
    private static let pngEnd = Data([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130])

    private static func decode(_ source: CGImageSource?, tail: () throws -> Data) throws -> CGImage {
        guard let source else { throw QError("Could not read the image.") }
        if CGImageSourceGetType(source) as String? == UTType.png.identifier,
           try tail() != pngEnd {
            throw QError("The PNG is incomplete. Capture the image again or choose a different file.")
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 6144,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw QError("Could not read the image. Try a PNG, JPEG or HEIC file.")
        }
        return image
    }

    static func load(_ file: URL) async throws -> CGImage {
        try Task.checkCancellation()
        guard file.isFileURL else { throw QError("Choose a local image.") }
        return try decode(CGImageSourceCreateWithURL(file as CFURL, nil)) {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            guard size >= pngEnd.count else { return Data() }
            try handle.seek(toOffset: size - UInt64(pngEnd.count))
            return try handle.read(upToCount: pngEnd.count) ?? Data()
        }
    }

    static func load(_ bytes: Data) async throws -> CGImage {
        try Task.checkCancellation()
        return try decode(CGImageSourceCreateWithData(bytes as CFData, nil)) { bytes.suffix(pngEnd.count) }
    }

    static func recognize(_ image: CGImage, language: String = "") async throws -> String {
        try await QVisionText.read(image, language: language)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func save(_ bytes: Data, name: String, ext: String,
                     destination: (String, String) throws -> URL = Q.uniqueOutput) async throws -> URL {
        try Task.checkCancellation()
        return try Q.writeExport(bytes, to: destination(name, ext), access: .ownerOnly)
    }

    static func hex(_ colour: NSColor) -> String? {
        guard let rgb = colour.usingColorSpace(.sRGB) else { return nil }
        let channels = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
        guard channels.allSatisfy(\.isFinite) else { return nil }
        return "#" + channels.map {
            String(format: "%02X", Int((min(1, max(0, $0)) * 255).rounded()))
        }.joined()
    }

    static func png(_ image: CGImage) async throws -> Data {
        try Task.checkCancellation()
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw QError("Could not create a PNG file.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw QError("Could not encode the image.") }
        return data as Data
    }

    // Only the system capture tool handles the click or drag and window selection.
    // Avoid a temporary image in a shared folder and remove it even on cancellation.
    typealias Command = @MainActor @Sendable (String, [String]) async throws -> String
    typealias Still = (png: Data, preview: CGImage)

    static func capture(interactive: Bool, run: Command = { try await Q.run($0, $1) }) async throws -> Still {
        try Task.checkCancellation()
        let fm = FileManager.default
        let folder = try QOwnerAccess.makeScratch()
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Screen.png")
        do {
            _ = try await run("/usr/sbin/screencapture", ["-x", "-t", "png", interactive ? "-i" : "-m", file.path])
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw QError("Capture cancelled or unavailable. Check Screen Recording access in System Settings → Privacy & Security.")
        }
        try Task.checkCancellation()
        guard fm.fileExists(atPath: file.path) else {
            throw QError("No image returned. Try selecting again without holding Control.")
        }
        let bytes = try Data(contentsOf: file)
        guard bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw QError("The screen capture did not return a PNG.")
        }
        let preview = try await load(bytes)
        try Task.checkCancellation()
        return (bytes, preview)
    }

    @MainActor static func take(interactive: Bool, window: NSWindow?, run: Command = { try await Q.run($0, $1) }) async throws -> Still {
        let opacity = window?.alphaValue ?? 1
        window?.alphaValue = 0
        defer { window?.alphaValue = opacity }
        try await Task.sleep(for: .milliseconds(180))
        return try await capture(interactive: interactive, run: run)
    }
}

// The live selection is a transparent, local window. It does not need a full
// display snapshot, global mouse events or Accessibility permission.
struct QScreenRegion {
    let display: CGDirectDisplayID
    let size: CGSize
    let rect: CGRect
    static let minimumEdge: CGFloat = 8

    static func clipped(from start: CGPoint, to end: CGPoint, in size: CGSize) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
               width: abs(end.x - start.x), height: abs(end.y - start.y))
            .integral.intersection(CGRect(origin: .zero, size: size))
    }

    /// Move the selection, or resize its lower-right corner, in display points.
    /// Start with a centered strip only when the user asks for an adjustment.
    static func adjusted(_ rect: CGRect, by delta: CGVector, resize: Bool, in size: CGSize) -> CGRect {
        let w = floor(size.width), h = floor(size.height)
        guard w.isFinite, h.isFinite, w >= minimumEdge, h >= minimumEdge else { return .zero }
        var r = rect
        if r.width < minimumEdge || r.height < minimumEdge ||
            !CGRect(x: 0, y: 0, width: w, height: h).contains(r) {
            r.size = CGSize(width: min(320, w), height: min(140, h))
            r.origin = CGPoint(x: floor((w - r.width) / 2), y: floor((h - r.height) / 2))
        }
        if resize {
            r.size.width = min(w - r.minX, max(minimumEdge, r.width + delta.dx))
            r.size.height = min(h - r.minY, max(minimumEdge, r.height + delta.dy))
        } else {
            r.origin.x = min(w - r.width, max(0, r.minX + delta.dx))
            r.origin.y = min(h - r.height, max(0, r.minY + delta.dy))
        }
        return r
    }

    func configuration(scale: CGFloat) throws -> SCStreamConfiguration {
        // Large Retina regions still get more than one sample per logical
        // point. Limit queued pixel memory without reducing normal text crops.
        guard rect.width.isFinite, rect.height.isFinite, !rect.isEmpty,
              CGRect(origin: .zero, size: size).contains(rect), scale.isFinite, scale > 0 else {
            throw QError("Choose a valid area on one display.")
        }
        let density = min(scale, 2880 / max(rect.width, rect.height))
        guard let width = Int(exactly: (rect.width * density).rounded()), width > 0,
              let height = Int(exactly: (rect.height * density).rounded()), height > 0 else {
            throw QError("Choose a valid area on one display.")
        }
        let config = QScreenLiveReader.configuration(width: width, height: height)
        config.sourceRect = rect
        return config
    }
}

// A stream changes only when screen content changes. Keep one waiting frame
// while Vision works, and copy pixels off the capture queue's IOSurfaces so
// an expanded preview or a slow first recognition cannot block the display.
final class QScreenFrames: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let delivery = AsyncThrowingStream<CGImage, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let queue = DispatchQueue(label: "quant.ocr.frames", qos: .userInitiated)
    private let lock = NSLock()
    private var latest: ObjectIdentifier?

    func superseded(_ frame: CGImage) -> Bool {
        lock.withLock { latest != ObjectIdentifier(frame) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        delivery.continuation.finish(throwing: error)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return }
        accept(status, sample.imageBuffer)
    }

    func accept(_ status: SCFrameStatus, _ buffer: CVPixelBuffer?) {
        switch status {
        case .idle: return
        case .started, .complete:
            guard let buffer else { return }
            guard let image = Self.copyFrame(buffer) else {
                delivery.continuation.finish(throwing: QError("Could not read the selected screen area."))
                return
            }
            lock.withLock { latest = ObjectIdentifier(image) }
            delivery.continuation.yield(image)
        default:
            delivery.continuation.finish(throwing: QError("Screen sharing stopped. Choose the area again."))
        }
    }

    private static func copyFrame(_ buffer: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let rowBytes = width * 4
        guard width > 0, height > 0, stride >= rowBytes,
              let address = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let data: Data
        if stride == rowBytes {
            data = Data(bytes: address, count: rowBytes * height)
        } else {
            // Padding belongs to the buffer allocation and can change even
            // when every visible pixel stays the same.
            var packed = Data(count: rowBytes * height)
            packed.withUnsafeMutableBytes { destination in
                guard let base = destination.baseAddress else { return }
                for row in 0..<height {
                    memcpy(base.advanced(by: row * rowBytes), address.advanced(by: row * stride), rowBytes)
                }
            }
            data = packed
        }
        guard let pixels = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: format), provider: pixels,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

struct QScreenLiveReader {
    static let rate: Int32 = 5
    let region: QScreenRegion?
    let filter: SCContentFilter
    let config: SCStreamConfiguration

    static func configuration(width: Int, height: Int) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.showsCursor = false
        config.streamName = "QUANT Live Reader"
        config.minimumFrameInterval = CMTime(value: 1, timescale: QScreenLiveReader.rate)
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.capturesAudio = false
        config.captureMicrophone = false
        return config
    }

    // Keep the system picker's window filter for the whole read. This path
    // never needs the list of displays or other apps' windows.
    init(window: SCContentFilter) throws {
        guard window.style == .window else { throw QError("The chosen source changed. Choose it again.") }
        let frame = try QShareSource.dimensions(for: window.contentRect.size,
                                                density: CGFloat(window.pointPixelScale), maxEdge: 2880)
        region = nil
        filter = window
        config = Self.configuration(width: frame.width, height: frame.height)
        config.ignoreShadowsSingleWindow = true
        config.scalesToFit = true
        config.preservesAspectRatio = true
    }

    init(_ region: QScreenRegion) async throws {
        self.region = region
        try Task.checkCancellation()
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw QError("Live capture unavailable. Check Screen Recording access in System Settings → Privacy & Security.")
        }
        guard let display = content.displays.first(where: { $0.displayID == region.display }) else {
            throw QError("The chosen display is no longer available.")
        }
        let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        config = try region.configuration(scale: CGFloat(filter.pointPixelScale))
    }

    @MainActor func read(language: String, receive: (CGImage, String, Bool) -> Void) async throws {
        try Task.checkCancellation()
        let frames = QScreenFrames()
        let stream = SCStream(filter: filter, configuration: config, delegate: frames)
        try stream.addStreamOutput(frames, type: .screen, sampleHandlerQueue: frames.queue)
        try await stream.startCapture()
        // Stop the underlying capture immediately, even when Vision is still
        // loading its model and cannot return control to the scan loop yet.
        let stop: @MainActor @Sendable () -> Void = { stream.stopCapture { _ in } }
        frames.delivery.continuation.onTermination = { _ in
            Task { @MainActor in stop() }
        }
        defer { withExtendedLifetime(stream) { frames.delivery.continuation.finish() } }
        let first = Task {
            try await Task.sleep(for: .seconds(8))
            frames.delivery.continuation.finish(throwing: QError("No screen frames arrived. Check Screen Recording access and try again."))
        }
        defer { first.cancel() }
        var iterator = frames.delivery.stream.makeAsyncIterator()
        try await withTaskCancellationHandler {
            try await Self.scan(language: language, every: .zero, frame: {
                guard let image = try await iterator.next(isolation: MainActor.shared) else { throw CancellationError() }
                first.cancel()
                if let region, CGDisplayBounds(region.display).size != region.size {
                    throw QError("Display layout changed. Select the live area again.")
                }
                return image
            }, superseded: frames.superseded, receive: receive)
        } onCancel: { frames.delivery.continuation.finish() }
    }

    // A window elsewhere on this display may change while this region stays
    // static. Compare all pixels off the main actor, including small glyphs.
    private static func samePixels(_ a: CGImage, _ b: CGImage) async -> Bool {
        if a === b { return true }
        guard a.width == b.width, a.height == b.height, a.bytesPerRow == b.bytesPerRow,
              a.bitmapInfo == b.bitmapInfo, a.bitsPerPixel == b.bitsPerPixel,
              let lhs = a.dataProvider?.data, let rhs = b.dataProvider?.data else { return false }
        return CFEqual(lhs, rhs)
    }

    @MainActor static func scan(language: String, every interval: Duration = .milliseconds(1000 / Int(rate)),
                                frame: () async throws -> CGImage,
                                superseded: (CGImage) -> Bool = { _ in false },
                                receive: (CGImage, String, Bool) -> Void) async throws {
        var previous: String?
        var lastFrame: CGImage?
        var first = true
        let clock = ContinuousClock()
        while true {
            try Task.checkCancellation()
            let deadline = clock.now.advanced(by: interval)
            let image = try await frame()
            if let lastFrame, await samePixels(lastFrame, image) {
                if interval > .zero { try await clock.sleep(until: deadline) }
                continue
            }
            let started = clock.now
            let recognized = try await QScreenImage.recognize(image, language: language)
            try Task.checkCancellation()
            // A cold model load can outlast an entire subtitle. Skip just
            // that first stale result, even if a busy scene keeps changing.
            if first {
                first = false
                if clock.now - started > .seconds(1), superseded(image) { continue }
            }
            lastFrame = image
            receive(image, recognized, previous != recognized)
            previous = recognized
            if interval > .zero { try await clock.sleep(until: deadline) }
        }
    }
}

extension QReaderLanguage {
    static func choices(translates: Bool) async -> [Self] {
        let languages: [Locale.Language]
        if translates {
            languages = await LanguageAvailability().supportedLanguages
        } else {
            languages = ((try? QVisionText.languages()) ?? [])
                .map { Locale.Language(identifier: $0) }
        }
        var seen = Set<String>()
        return languages.map { Self(code: $0) }.filter { seen.insert($0.id).inserted }
            .sorted { $0.name < $1.name }
    }
}

// One SwiftUI translation session per changed passage. Its lifetime also bounds
// the system download sheet, and changing tools removes the pending request.
struct QReaderTranslation: Identifiable {
    let id = UUID()
    let text: String
    let from: Locale.Language?
    let to: Locale.Language

    init?(text: String, source: String, target: String, choices: [QReaderLanguage]) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, source != target, let to = choices.first(where: { $0.id == target }) else { return nil }
        let from = choices.first(where: { $0.id == source })
        guard source.isEmpty || from != nil else { return nil }
        self.text = value
        self.from = from?.code
        self.to = to.code
    }

    func availability() async throws -> LanguageAvailability.Status {
        try Task.checkCancellation()
        let languages = LanguageAvailability()
        let status: LanguageAvailability.Status
        if let from {
            status = await languages.status(from: from, to: to)
        } else {
            status = try await languages.status(for: text, to: to)
        }
        try Task.checkCancellation()
        return status
    }

    // Reuse already translated chat rows only when the previous translation
    // preserved the line boundaries. Support both appending and scrolling.
    func newLines(after previous: TranslationSession.Response) -> (translated: [String], remaining: String)? {
        guard previous.targetLanguage.isEquivalent(to: to),
              from?.isEquivalent(to: previous.sourceLanguage) != false else { return nil }
        let old = previous.sourceText.split(whereSeparator: \.isNewline)
        let translated = previous.targetText.split(whereSeparator: \.isNewline)
        let current = text.split(whereSeparator: \.isNewline)
        guard old.count == translated.count, !old.isEmpty, !current.isEmpty else { return nil }
        var count = zip(old, current).prefix { $0 == $1 }.count
        var start = 0
        for n in stride(from: min(old.count, current.count), to: count, by: -1) {
            if old.suffix(n).elementsEqual(current.prefix(n)) {
                count = n
                start = old.count - n
                break
            }
        }
        guard count > 0 else { return nil }
        let remaining = current.dropFirst(count).joined(separator: "\n")
        if from == nil && !remaining.isEmpty && remaining.count < 8 { return nil }
        return (translated[start..<(start + count)].map(String.init), remaining)
    }

    func perform(using session: TranslationSession,
                 previous: TranslationSession.Response? = nil) async throws -> TranslationSession.Response {
        guard try await availability() != .unsupported else { throw TranslationError.unsupportedLanguagePairing }
        if let previous, let rows = newLines(after: previous) {
            let extra = rows.remaining.isEmpty ? nil : try await session.translate(rows.remaining)
            try Task.checkCancellation()
            if extra?.sourceLanguage.isEquivalent(to: previous.sourceLanguage) != false {
                let translated = rows.translated + (extra.map { [$0.targetText] } ?? [])
                return TranslationSession.Response(sourceLanguage: previous.sourceLanguage, targetLanguage: to,
                                                   sourceText: text, targetText: translated.joined(separator: "\n"))
            }
        }
        let result = try await session.translate(text)
        try Task.checkCancellation()
        return result
    }

    // Short chat fragments, punctuation or a sentence in the target language
    // should not terminate live reading. A new passage can be translatable.
    func waitForNewText(after error: Error) -> Bool {
        switch error {
        case TranslationError.nothingToTranslate: return true
        case TranslationError.unableToIdentifyLanguage, TranslationError.unsupportedSourceLanguage,
             TranslationError.unsupportedLanguagePairing: return from == nil
        default: return false
        }
    }
}

struct QReaderTranslationState {
    private(set) var pending: QReaderTranslation?
    private(set) var response: TranslationSession.Response?
    private(set) var queue = [QReaderTranslation]()

    mutating func begin(_ request: QReaderTranslation) {
        queue.removeAll()
        pending = request
        response = nil
    }

    // Keep scanning during translation. Absorb short bursts, then favor the
    // newest subtitles over an increasingly delayed replay of old text.
    mutating func enqueue(_ request: QReaderTranslation) {
        guard pending != nil else { pending = request; return }
        if queue.count == 2 { queue.removeFirst() }
        queue.append(request)
    }

    mutating func cancel() {
        pending = nil
        queue.removeAll()
    }

    mutating func finish(_ request: QReaderTranslation, with response: TranslationSession.Response? = nil) -> Bool {
        guard pending?.id == request.id else { return false }
        pending = queue.isEmpty ? nil : queue.removeFirst()
        if let response { self.response = response }
        return true
    }
}
