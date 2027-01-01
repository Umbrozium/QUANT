import ScreenCaptureKit

enum QShareSource {
    case window, display

    var style: SCShareableContentStyle { self == .window ? .window : .display }

    // Both recording and mirroring accept points from the picker and send
    // whole, even pixel dimensions to the encoder. Never upscale the source.
    static func dimensions(for size: CGSize, density: CGFloat, maxEdge: Int,
                           maxPixels: Int? = nil) throws -> (width: Int, height: Int) {
        guard size.width.isFinite, size.height.isFinite, min(size.width, size.height) > 0,
              density.isFinite, density > 0 else {
            throw QError("This source has no visible area. Choose a different window or display.")
        }
        var scale = min(density, CGFloat(maxEdge) / max(size.width, size.height))
        if let maxPixels {
            scale = min(scale, (CGFloat(maxPixels) / (size.width * size.height)).squareRoot())
        }
        guard let width = Int(exactly: (size.width * scale).rounded(.down)),
              let height = Int(exactly: (size.height * scale).rounded(.down)),
              min(width, height) >= 16 else {
            throw QError("This window is too small. Enlarge it and try again.")
        }
        return (width & ~1, height & ~1)
    }

    var configuration: SCContentSharingPickerConfiguration {
        var config = SCContentSharingPickerConfiguration()
        config.allowedPickerModes = self == .window ? [.singleWindow] : [.singleDisplay]
        config.allowsChangingSelectedContent = false
        return config
    }
}

/// ScreenCaptureKit has one picker for the entire app. Keep its ownership
/// with the session, and use a new observer for each request so a delayed
/// callback from a dismissed request cannot grant the next one.
@MainActor
final class QSourcePicker: NSObject, SCContentSharingPickerObserver {
    typealias Reply = (Result<SCContentFilter?, Error>) -> Void
    private static weak var current: QSourcePicker?
    private let source: QShareSource
    private var reply: Reply?

    init(_ source: QShareSource, excludingBundleID: String? = nil, reply: @escaping Reply) throws {
        guard Self.current == nil else {
            throw QError("Finish the other screen sharing session before choosing a source.")
        }
        self.source = source
        self.reply = reply
        super.init()
        Self.current = self
        let picker = SCContentSharingPicker.shared
        var config = source.configuration
        if let excludingBundleID { config.excludedBundleIDs = [excludingBundleID] }
        picker.defaultConfiguration = config
        picker.add(self)
        picker.isActive = true
        picker.present(using: source.style)
    }

    func close() {
        guard Self.current === self else { return }
        reply = nil
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.isActive = false
        Self.current = nil
    }

    private func resolve(_ result: Result<SCContentFilter?, Error>) {
        guard Self.current === self, let reply else { return }
        self.reply = nil
        if case .success(let filter?) = result, filter.style != source.style {
            reply(.failure(QError("The chosen source changed. Choose it again.")))
        } else {
            reply(result)
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor in self.resolve(.success(nil)) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in self.resolve(.failure(error)) }
    }

    // Foundation retains the filter until the main run loop invokes this
    // selector. The delegate callback does not use it after the handoff.
    @objc private func receiveFilter(_ filter: SCContentFilter) {
        resolve(.success(filter))
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                                         for stream: SCStream?) {
        guard stream == nil else { return }
        perform(#selector(receiveFilter(_:)), on: .main, with: filter, waitUntilDone: false)
    }
}
