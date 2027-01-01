import Accelerate
import AppKit
import Combine
import ImageIO

// MARK: - Display colour

/// Shared tone curve for local previews and explicit, temporary display adjustments.
struct SystemTonePreview: Equatable, Codable {
    var shadows = 0.0
    var highlights = 0.0
    var gamma = 1.0
    var warmth = 0.0

    var valid: Bool {
        (0.6...1.8).contains(gamma) && [shadows, highlights, warmth].allSatisfy { (-100...100).contains($0) }
    }

    func channel(_ input: Double, temperature: Double) -> Double {
        let x = pow(min(1, max(0, input)), 1 / max(0.1, gamma))
        let lift = 0.009 * (shadows * pow(1 - x, 2) + highlights * x * x)
        let adjusted = x + x * (1 - x) * lift
        return min(1, max(0, adjusted * (1 - max(0, temperature * warmth) / 500)))
    }
}

/// Compose the same slider curve used for photos with each calibrated channel.
/// Preserve the unmodified samples separately for an exact, display-local restore.
struct SystemDisplayTable: Equatable {
    let red, green, blue: [CGGammaValue]

    var valid: Bool {
        (2...65_536).contains(red.count) && red.count == green.count && red.count == blue.count &&
            [red, green, blue].allSatisfy { values in
                values.allSatisfy { (0...1).contains($0) } && values[0] < values[values.count - 1]
            }
    }

    func adjusted(_ tone: SystemTonePreview) throws -> Self {
        guard valid, tone.valid else { throw QError("Invalid colour settings. Use the preview instead.") }
        guard tone != .init() else { return self }
        func map(_ values: [CGGammaValue], _ temperature: Double) -> [CGGammaValue] {
            let last = values.count - 1
            return values.indices.map { i in
                let x = tone.channel(Double(i) / Double(last), temperature: temperature) * Double(last)
                let lower = Int(x)
                let fraction = Float(x - Double(lower))
                return values[lower] + (values[min(last, lower + 1)] - values[lower]) * fraction
            }
        }
        let result = Self(red: map(red, -1), green: map(green, 0), blue: map(blue, 1))
        guard result.valid else { throw QError("This display cannot safely apply those settings.") }
        return result
    }

    // Drivers may quantize the first read after a write. Once verified, compare
    // the actual readback exactly to avoid replacing a subsequent external edit.
    func matchesWrite(_ other: Self) -> Bool {
        red.count == other.red.count && valid && other.valid &&
            zip([red, green, blue], [other.red, other.green, other.blue]).allSatisfy { a, b in
                zip(a, b).allSatisfy { abs($0 - $1) <= 1.0 / 255 }
            }
    }
}

struct SystemDisplayTarget: Equatable {
    let id: CGDirectDisplayID
    let uuid: String
    let profile: Data
}

@MainActor
protocol SystemDisplayDevice {
    func identify(_ id: CGDirectDisplayID) throws -> SystemDisplayTarget
    func read(_ id: CGDirectDisplayID) throws -> SystemDisplayTable
    func write(_ table: SystemDisplayTable, to target: SystemDisplayTarget) throws
}

private struct MacDisplayDevice: SystemDisplayDevice {
    func identify(_ id: CGDirectDisplayID) throws -> SystemDisplayTarget {
        guard id != 0, CGDisplayIsOnline(id) != 0, CGDisplayIsActive(id) != 0, CGDisplayIsAsleep(id) == 0 else {
            throw QError("The display is disconnected or asleep.")
        }
        guard CGDisplayIsInMirrorSet(id) == 0, CGDisplayIsInHWMirrorSet(id) == 0 else {
            throw QError("Turn off mirroring to adjust just this display.")
        }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
              let profile = CGDisplayCopyColorSpace(id).copyICCData() as Data?, !profile.isEmpty else {
            throw QError("macOS could not identify this display and its colour profile.")
        }
        return SystemDisplayTarget(id: id, uuid: CFUUIDCreateString(nil, uuid) as String, profile: profile)
    }

    func read(_ id: CGDirectDisplayID) throws -> SystemDisplayTable {
        let capacity = CGDisplayGammaTableCapacity(id)
        guard (2...65_536).contains(capacity) else {
            throw QError("This display does not expose adjustable colour curves.")
        }
        var red = [CGGammaValue](repeating: 0, count: Int(capacity))
        var green = red, blue = red
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(id, capacity, &red, &green, &blue, &count) == .success,
              (2...capacity).contains(count) else {
            throw QError("macOS could not read this display’s colour curves.")
        }
        let n = Int(count)
        return SystemDisplayTable(red: Array(red.prefix(n)), green: Array(green.prefix(n)), blue: Array(blue.prefix(n)))
    }

    func write(_ table: SystemDisplayTable, to target: SystemDisplayTarget) throws {
        guard table.valid, try identify(target.id) == target else {
            throw QError("The display or profile changed. Check Displays in System Settings.")
        }
        guard CGSetDisplayTransferByTable(target.id, UInt32(table.red.count), table.red, table.green, table.blue) == .success else {
            throw QError("macOS declined this adjustment. Use the preview or open Displays.")
        }
    }
}

/// One session for QUANT's single tool window. Cleanup also runs synchronously
/// from the app delegate, independently of SwiftUI teardown order.
@MainActor
final class SystemDisplayAdjustment: ObservableObject {
    static let shared = SystemDisplayAdjustment(device: MacDisplayDevice())
    static let testSeconds = 15

    private struct Change {
        let target: SystemDisplayTarget
        let original: SystemDisplayTable
        var applied: SystemDisplayTable
        var verified = false
    }

    enum Phase: Equatable { case preview, testing(Int), kept, restoreNeeded }
    @Published private(set) var phase = Phase.preview
    @Published private(set) var message = ""
    @Published private(set) var unavailable = ""
    private let device: SystemDisplayDevice
    private var selected: SystemDisplayTarget?
    private var change: Change?
    private var timer: Task<Void, Never>?
    private var deadline: ContinuousClock.Instant?

    init(device: SystemDisplayDevice) { self.device = device }

    var active: Bool { phase != .preview }
    var canApply: Bool { selected != nil && !active }

    func select(_ id: CGDirectDisplayID) {
        if let change, change.target.id != id || phase == .restoreNeeded { restore() }
        if selected?.id != id && !active { message = "" }
        selected = nil
        do {
            let target = try device.identify(id)
            let current = try device.read(id)
            guard current.valid else { throw QError("The current colour curves cannot be backed up safely.") }
            if let change, change.target.id == id, phase != .restoreNeeded,
               change.target != target || change.applied != current {
                finish(String(localized: "Display settings changed elsewhere. QUANT left them untouched."))
            }
            selected = target
            unavailable = ""
        } catch {
            if change != nil && phase != .restoreNeeded { restore() }
            unavailable = String(localized: "Preview only. \(error.localizedDescription)")
        }
    }

    func apply(_ tone: SystemTonePreview, to id: CGDirectDisplayID,
               wait: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void = {
                   try await Task.sleep(until: $0, clock: .continuous)
               }) {
        guard !active, let target = selected, target.id == id, tone != .init() else { return }
        do {
            guard try device.identify(id) == target else {
                select(id)
                throw QError("Display settings changed. Check the selected display before applying again.")
            }
            let original = try device.read(id)
            let adjusted = try original.adjusted(tone)
            guard adjusted != original else { throw QError("These settings have no effect on this display.") }
            change = Change(target: target, original: original, applied: adjusted)
            try device.write(adjusted, to: target)
            let actual = try device.read(id)
            guard actual != original, actual.matchesWrite(adjusted) else {
                throw QError("macOS did not confirm the adjustment. Use the preview or open Displays.")
            }
            change?.applied = actual
            change?.verified = true
            message = ""
            let seconds = Self.testSeconds
            phase = .testing(seconds)
            let start = ContinuousClock.now
            deadline = start.advanced(by: .seconds(seconds))
            timer = Task { [weak self] in
                do {
                    for elapsed in 1...seconds {
                        try Task.checkCancellation()
                        try await wait(start.advanced(by: .seconds(elapsed)))
                        try Task.checkCancellation()
                        if elapsed < seconds { self?.phase = .testing(seconds - elapsed) }
                    }
                } catch {
                    if Task.isCancelled { return }
                }
                self?.restore()
            }
        } catch {
            restore()
            if !active { message = error.localizedDescription }
        }
    }

    func keep() {
        guard case .testing = phase, let deadline else { return }
        guard ContinuousClock.now < deadline else { restore(); return }
        stopTimer()
        phase = .kept
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
        deadline = nil
    }

    private func finish(_ status: String) {
        stopTimer()
        change = nil
        phase = .preview
        message = status
    }

    func restore() {
        guard let change else { return }
        stopTimer()
        let id = change.target.id
        do {
            guard try device.identify(id) == change.target else {
                finish(String(localized: "The display or profile changed. QUANT left the new settings untouched."))
                return
            }
            let current = try device.read(id)
            guard current.valid else { throw QError("macOS returned unreadable colour curves.") }
            if current != change.original {
                guard current == change.applied || (!change.verified && current.matchesWrite(change.applied)) else {
                    finish(String(localized: "Display settings changed elsewhere. QUANT left them untouched."))
                    return
                }
                try device.write(change.original, to: change.target)
                let restored = try device.read(id)
                guard restored != current, restored.matchesWrite(change.original) else {
                    throw QError("macOS did not confirm the original colours.")
                }
            }
            finish(String(localized: "Original colours restored."))
        } catch {
            // Keep the backup for Retry, reconnect, tool exit and quit.
            phase = .restoreNeeded
            message = String(localized: "Couldn’t restore the display. \(error.localizedDescription)")
        }
    }
}

/// Store only slider values. No photo data, paths or monitor IDs are persisted.
struct SystemToneLibrary {
    struct Preset: Identifiable, Codable, Equatable {
        let name: String
        let tone: SystemTonePreview
        var id: String { name.lowercased() }
    }

    private(set) var items: [Preset] = []

    init() {}

    init(data: Data) throws {
        if data.isEmpty { return }
        for item in try JSONDecoder().decode([Preset].self, from: data).reversed() {
            try save(item.tone, named: item.name)
        }
    }

    func encoded() throws -> Data { try JSONEncoder().encode(items) }

    func find(_ name: String) -> Preset? {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return items.first { $0.id == key }
    }

    mutating func save(_ tone: SystemTonePreview, named rawName: String) throws {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 60, name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw QError("Enter a preset name of 1–60 characters on a single line.")
        }
        guard tone.valid else { throw QError("This preset has invalid slider values.") }
        let item = Preset(name: name, tone: tone)
        remove(item)
        items.insert(item, at: 0)
    }

    mutating func remove(_ preset: Preset) { items.removeAll { $0.id == preset.id } }
}

/// One bounded, orientation-corrected sRGB thumbnail shared by both previews.
struct SystemPreviewPhoto {
    let original: CGImage
    private let pixels: Data
    private static let flags = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue).union(.byteOrder32Big)

    static func load(_ url: URL) async throws -> Self {
        try Task.checkCancellation()
        guard url.isFileURL, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw QError("Choose a local image in a supported format.")
        }
        return try Self(source: source)
    }

    init(source: CGImageSource) throws {
        let maxSide = 1440
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 400_000_000 / h else {
            throw QError("Choose a valid photo up to 400 megapixels.")
        }
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxSide, max(w, h))
        ] as CFDictionary),
              (1...maxSide).contains(thumbnail.width), (1...maxSide).contains(thumbnail.height) else {
            throw QError("Could not decode this photo for preview.")
        }
        try Task.checkCancellation()
        let width = thumbnail.width, height = thumbnail.height
        var data = Data(count: width * height * 4)
        let status = data.withUnsafeMutableBytes { bytes in
            var buffer = vImage_Buffer(data: bytes.baseAddress, height: vImagePixelCount(height),
                                       width: vImagePixelCount(width), rowBytes: width * 4)
            // A nil colour space in vImage_CGImageFormat requests sRGB for RGB formats.
            var format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: nil,
                                               bitmapInfo: Self.flags, version: 0, decode: nil, renderingIntent: .defaultIntent)
            return vImageBuffer_InitWithCGImage(&buffer, &format, nil, thumbnail, vImage_Flags(kvImageNoAllocate))
        }
        guard status == kvImageNoError else { throw QError("Could not convert this photo to sRGB.") }
        pixels = data
        original = try Self.image(data, width, height)
    }

    private static func image(_ data: Data, _ width: Int, _ height: Int) throws -> CGImage {
        guard let provider = CGDataProvider(data: data as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: space, bitmapInfo: flags,
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw QError("Could not create the photo preview.") }
        return image
    }

    func adjusted(_ tone: SystemTonePreview) async throws -> CGImage {
        try Task.checkCancellation()
        guard tone != .init() else { return original }
        guard tone.valid else { throw QError("Invalid preview settings.") }
        func table(_ temperature: Double) -> [UInt8] {
            (0...255).map { UInt8((tone.channel(Double($0) / 255, temperature: temperature) * 255).rounded()) }
        }
        var data = pixels
        let status = data.withUnsafeMutableBytes { bytes in
            var buffer = vImage_Buffer(data: bytes.baseAddress, height: vImagePixelCount(original.height),
                                       width: vImagePixelCount(original.width), rowBytes: original.bytesPerRow)
            var output = buffer
            // The input is straight RGBA. Remap RGB in place and preserve alpha.
            return vImageTableLookUp_ARGB8888(&buffer, &output, table(-1), table(0), table(1),
                                              Array(UInt8.min...UInt8.max), vImage_Flags(kvImageNoFlags))
        }
        guard status == kvImageNoError else { throw QError("Could not apply the preview settings.") }
        try Task.checkCancellation()
        return try Self.image(data, original.width, original.height)
    }
}

/// One render in flight and one replaceable request. A continuous slider
/// gesture must still update the photo before the pointer is released.
@MainActor
final class SystemToneRenderer {
    private var pending: SystemTonePreview?
    private var nextFrame = ContinuousClock.now

    func request(_ tone: SystemTonePreview) { pending = tone }

    func render(_ photo: SystemPreviewPhoto, publish: (CGImage) -> Void) async throws {
        while pending != nil {
            try Task.checkCancellation()
            if nextFrame > .now { try await Task.sleep(until: nextFrame, clock: .continuous) }
            try Task.checkCancellation()
            guard let tone = pending else { return }
            pending = nil
            nextFrame = .now.advanced(by: .milliseconds(16))
            let frame = try await photo.adjusted(tone)
            try Task.checkCancellation()
            publish(frame)
        }
    }
}

/// A separate preview window, never a gamma table or a system-wide overlay.
/// The injected wait and close closures let tests run without a display.
@MainActor
final class SystemPreviewSession: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var remaining = 0
    private var timer: Task<Void, Never>?
    private var dismiss: (() -> Void)?

    func start(wait: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void = {
        try await Task.sleep(until: $0, clock: .continuous)
    }, dismiss: @escaping () -> Void) {
        stop()
        self.dismiss = dismiss
        remaining = 10
        let start = ContinuousClock.now
        timer = Task { [weak self] in
            do {
                for elapsed in 1...10 {
                    try Task.checkCancellation()
                    try await wait(start.advanced(by: .seconds(elapsed)))
                    try Task.checkCancellation()
                    self?.remaining = 10 - elapsed
                }
            } catch {
                if Task.isCancelled { return }
            }
            self?.stop()
        }
    }

    func stop() {
        guard timer != nil || dismiss != nil else { return }
        timer?.cancel()
        timer = nil
        remaining = 0
        let close = dismiss
        dismiss = nil
        close?()
    }

    func windowWillClose(_ notification: Notification) {
        dismiss = nil
        stop()
    }
}
