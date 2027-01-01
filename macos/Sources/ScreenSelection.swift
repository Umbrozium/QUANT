import AppKit

// The selection overlay only collects coordinates.
// The owner receives one display-local rectangle, or nil on cancellation.
final class QScreenRegionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    private var callback: ((QScreenRegion?) -> Void)?
    private weak var original: NSWindow?
    private var originalAlpha: CGFloat = 1

    init(screen: NSScreen, display: CGDirectDisplayID, completion: @escaping (QScreenRegion?) -> Void) {
        let size = screen.frame.size
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        callback = completion
        original = NSApp.keyWindow
        originalAlpha = original?.alphaValue ?? 1
        isReleasedWhenClosed = false
        isOpaque = false
        hasShadow = false
        backgroundColor = .clear
        level = .popUpMenu
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        setFrame(screen.frame, display: false)
        let canvas = QScreenRegionCanvas(frame: CGRect(origin: .zero, size: size))
        canvas.selected = { [weak self] rect in
            self?.finish(QScreenRegion(display: display, size: size, rect: rect))
        }
        contentView = canvas
        initialFirstResponder = canvas
    }

    func present() {
        original?.alphaValue = 0
        makeKeyAndOrderFront(nil)
        makeFirstResponder(contentView)
    }

    func finish(_ region: QScreenRegion? = nil) {
        guard let action = callback else { return }
        callback = nil
        original?.alphaValue = originalAlpha
        orderOut(nil)
        action(region)
    }

    override func resignKey() {
        super.resignKey()
        finish()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { finish() } else { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) { finish() }
}

final class QScreenRegionCanvas: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var selected: ((CGRect) -> Void)?
    private var start: CGPoint?
    private var area: CGRect = .zero

    private var instructions: String {
        if area.isEmpty {
            return String(localized: "Drag over text or use the arrow keys to select an area. Esc cancels.")
        }
        return String(localized: "Arrows move · Shift resizes · Option steps 1 pt · Return starts reading · Esc cancels")
    }

    private var coordinates: String {
        guard !area.isEmpty else { return "" }
        return String(localized: "X \(Int(area.minX)) · Y \(Int(area.minY)) · \(Int(area.width)) × \(Int(area.height)) pt")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Live reading area"))
        setAccessibilityHelp(instructions)
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control]).isEmpty else { return }
        if event.keyCode == 53 { window?.cancelOperation(nil); return }
        guard start == nil, let key = event.specialKey else { return }
        let step: CGFloat = event.modifierFlags.contains(.option) ? 1 : 10
        let delta: CGVector
        switch key {
        case .carriageReturn, .enter:
            if !area.isEmpty && !event.isARepeat { selected?(area) }
            return
        case .leftArrow: delta = CGVector(dx: -step, dy: 0)
        case .rightArrow: delta = CGVector(dx: step, dy: 0)
        case .upArrow: delta = CGVector(dx: 0, dy: -step)
        case .downArrow: delta = CGVector(dx: 0, dy: step)
        default: return
        }
        area = QScreenRegion.adjusted(area, by: delta, resize: event.modifierFlags.contains(.shift), in: bounds.size)
        updateReadout()
    }

    private func updateReadout() {
        needsDisplay = true
        setAccessibilityHelp(instructions)
        setAccessibilityValue(coordinates)
        if window?.isKeyWindow == true { NSAccessibility.post(element: self, notification: .valueChanged) }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func rightMouseDown(with event: NSEvent) { window?.cancelOperation(nil) }

    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        area = .zero
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        area = QScreenRegion.clipped(from: start, to: convert(event.locationInWindow, from: nil), in: bounds.size)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard start != nil else { return }
        mouseDragged(with: event)
        start = nil
        if area.width >= QScreenRegion.minimumEdge && area.height >= QScreenRegion.minimumEdge { selected?(area) }
        else { area = .zero; updateReadout() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let shade = NSBezierPath(rect: bounds)
        if !area.isEmpty { shade.appendRect(area) }
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.33).setFill()
        shade.fill()
        if !area.isEmpty {
            let outline = NSBezierPath(rect: area)
            NSColor.black.withAlphaComponent(0.65).setStroke()
            outline.lineWidth = 3
            outline.stroke()
            NSColor.systemMint.setStroke()
            outline.lineWidth = 1.5
            outline.stroke()
        }
        guard start == nil else { return }
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineSpacing = 3
        // Never place instructions over the words the user is trying to read.
        // Prefer a short reminder if the available margin is narrow.
        let above = area.isEmpty || area.midY >= bounds.midY
        let space = area.isEmpty ? bounds.height : (above ? area.minY : bounds.height - area.maxY)
        let labels = area.isEmpty ? [instructions] : [
            instructions + "\n" + coordinates, String(localized: "Return to read · Esc to cancel") + "\n" + coordinates,
            coordinates
        ]
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        for message in labels {
            let text = NSAttributedString(string: message, attributes: [
                .font: NSFont.systemFont(ofSize: 15, weight: .medium), .paragraphStyle: style, .foregroundColor: NSColor.white
            ])
            let width = min(780, max(1, bounds.width - 44), ceil(text.size().width) + 2)
            let height = ceil(text.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                                options: options).height)
            guard height + 32 <= space else { continue }
            let inset = min(48, floor((space - height) / 2))
            let y = above ? inset : bounds.height - height - inset
            let label = CGRect(x: bounds.midX - width / 2, y: y, width: width, height: height)
            NSColor.black.withAlphaComponent(0.8).setFill()
            NSBezierPath(roundedRect: label.insetBy(dx: -14, dy: -10), xRadius: 12, yRadius: 12).fill()
            text.draw(with: label, options: options)
            break
        }
    }
}
