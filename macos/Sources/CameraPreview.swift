import AppKit
import Combine
import QuartzCore

@MainActor
final class BridgePreviewView: NSView {
    private weak var feed: BridgeCameraFeed?
    private var subscription: AnyCancellable?
    private var pending: CGImage?
    private var changed = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(String(localized: "Phone camera preview"))
    }

    required init?(coder: NSCoder) { nil }

    func bind(_ camera: BridgeCameraFeed) {
        guard feed !== camera else { return }
        feed = camera
        subscription = camera.$preview.sink { [weak self] frame in
            self?.pending = frame
            self?.changed = true
            self?.needsDisplay = true
        }
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        guard changed else { return }
        changed = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = pending
        CATransaction.commit()
        if pending != nil { feed?.didDisplay() }
        pending = nil
    }
}
