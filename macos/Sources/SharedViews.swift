import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Panels opt in only during an operation the user explicitly started.
// Preview loads and live controls keep their immediate stop-on-leave behavior.
enum QActiveWork: Equatable {
    case exporting, downloading, restoring, moving, trashing

    var title: String {
        switch self {
        case .exporting: String(localized: "Stop this export?")
        case .downloading: String(localized: "Stop this download?")
        case .restoring: String(localized: "Stop restoring files?")
        case .moving: String(localized: "Stop moving files?")
        case .trashing: String(localized: "Moving the app to the Trash")
        }
    }

    var message: String {
        switch self {
        case .exporting, .restoring: String(localized: "Leaving this tool stops the current job. Files already saved will stay in their folder.")
        case .downloading: String(localized: "Leaving this tool cancels the download. You’ll need to start it again.")
        case .moving: String(localized: "Leaving this tool stops the remaining moves. Files already moved will stay where they are.")
        case .trashing: String(localized: "Wait for Finder to finish this move before leaving the tool.")
        }
    }
}

struct QActiveWorkKey: PreferenceKey {
    static let defaultValue: QActiveWork? = nil
    static func reduce(value: inout QActiveWork?, nextValue: () -> QActiveWork?) {
        if let next = nextValue() { value = next }
    }
}

extension View {
    func activeWork(_ work: QActiveWork, when active: Bool) -> some View {
        preference(key: QActiveWorkKey.self, value: active ? work : nil)
    }

    func fileOperation(_ work: QActiveWork, task: Binding<Task<Void, Never>?>, confirm: Bool = true) -> some View {
        activeWork(work, when: confirm && task.wrappedValue?.isCancelled == false)
            .onDisappear { task.wrappedValue?.cancel() }
    }
}

extension Q {
    /// Avoid a nested modal event loop. AppKit restores focus when the sheet
    /// ends, including when a file is selected from the Go to Folder panel.
    @MainActor static func presentChooser(_ panel: NSOpenPanel,
                                          completion: @escaping @MainActor ([URL]) -> Void) {
        // The first click after launch can arrive before AppKit assigns the key window.
        guard let parent = NSApp.mainWindow ?? NSApp.keyWindow ?? NSApp.windows.first(where: {
                  $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized && !($0 is NSPanel)
              }),
              parent.attachedSheet == nil else { return }
        panel.beginSheetModal(for: parent) { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            completion(panel.urls)
        }
    }

    @MainActor static func pickFiles(_ types: [UTType] = [.item], multiple: Bool = false,
                                     completion: @escaping @MainActor ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = multiple
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = types
        presentChooser(panel, completion: completion)
    }

    @MainActor static func pickFile(_ types: [UTType] = [.item],
                                    completion: @escaping @MainActor (URL) -> Void) {
        pickFiles(types) { urls in
            if let file = urls.first { completion(file) }
        }
    }

    @MainActor static func pickFolder(message: String? = nil, _ completion: @escaping @MainActor (URL) -> Void) {
        let panel = NSOpenPanel()
        if let message { panel.message = message }
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Choose")
        presentChooser(panel) { urls in
            if let folder = urls.first { completion(folder) }
        }
    }
    static var copyIssue: String { String(localized: "Could not copy. Try again.") }

    @MainActor @discardableResult
    static func copy(_ string: String, to board: NSPasteboard = .general) -> Bool {
        board.clearContents()
        return board.setString(string, forType: .string)
    }

    @MainActor static func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

/// Keep the action name stable for VoiceOver while reporting the write result.
struct QCopyButton: View {
    let text: String
    var title = String(localized: "Copy")
    var hint: String?
    @State private var copied: Bool?

    private var feedback: String? {
        copied.map { $0 ? String(localized: "Copied") : Q.copyIssue }
    }

    var body: some View {
        Button {
            copied = Q.copy(text)
        } label: {
            Label(title, systemImage: copied.map { $0 ? "checkmark" : "exclamationmark.triangle" } ?? "doc.on.doc")
        }
        .help(feedback ?? hint ?? title)
        .accessibilityLabel(Text(verbatim: hint ?? title))
        .accessibilityValue(Text(verbatim: feedback ?? ""))
        .disabled(text.isEmpty)
        .onChange(of: text) { copied = nil }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = nil }
        }
    }
}

struct ResultFile: View {
    let url: URL
    // Unknown files can still be revealed in Finder for inspection.
    static func canOpen(_ url: URL) -> Bool {
        guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension),
              url.pathExtension.lowercased() == "txt" ||
                [.audio, .movie, .image, .pdf].contains(where: { type.conforms(to: $0) }) else { return false }
        // URL resource values may still describe a file that has since been replaced.
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG
            && metadata.st_mode & 0o111 == 0
    }
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(MacInk.success)
            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
            Spacer(minLength: 4)
            if Self.canOpen(url) {
                Button("Open") { if Self.canOpen(url) { NSWorkspace.shared.open(url) } }
            }
            Button("Show in Finder") { Q.reveal(url) }
        }
        .padding(12)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
    }
}

// SwiftUI draws one tick per step. Keep precise input without constructing
// hundreds of tick marks on each audio or colour adjustment panel.
struct QStepSlider<Value: BinaryFloatingPoint>: NSViewRepresentable {
    let label: String
    let value: Binding<Value>
    let range: ClosedRange<Value>
    let step: Double
    let unit: String

    init(_ label: String, value: Binding<Value>, in range: ClosedRange<Value>, step: Double = 1, unit: String = "") {
        self.label = label
        self.value = value
        self.range = range
        self.step = step
        self.unit = unit
    }

    func makeNSView(context: Context) -> QStepControl {
        let slider = QStepControl()
        slider.isVertical = false
        slider.isContinuous = true
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return slider
    }

    func updateNSView(_ slider: QStepControl, context: Context) {
        if slider.isEnabled != context.environment.isEnabled { slider.isEnabled = context.environment.isEnabled }
        slider.configure(label, range: Double(range.lowerBound)...Double(range.upperBound),
                         step: step, unit: unit, value: Double(value.wrappedValue)) { [value] next in
            if value.wrappedValue != Value(next) { value.wrappedValue = Value(next) }
        }
    }
}

final class QStepControl: NSSlider {
    private var step = 1.0
    private var unit = ""
    private var changed: (Double) -> Void = { _ in }

    func configure(_ label: String, range: ClosedRange<Double>, step: Double, unit: String,
                   value: Double, changed: @escaping (Double) -> Void) {
        if target == nil {
            target = self
            action = #selector(moved)
            setAccessibilityElement(true)
            setAccessibilityRole(.slider)
        }
        if minValue != range.lowerBound { minValue = range.lowerBound }
        if maxValue != range.upperBound { maxValue = range.upperBound }
        self.step = step
        self.unit = unit
        self.changed = changed
        if altIncrementValue != step { altIncrementValue = step }
        if accessibilityLabel() != label { setAccessibilityLabel(label) }
        if doubleValue != value { doubleValue = value }
    }

    @objc private func moved() { apply(doubleValue) }

    private func apply(_ value: Double) {
        guard isEnabled, value.isFinite else { return }
        let scale = 1 / step
        // A clip's last millisecond can fall between ticks. Always let the
        // user reach either exact endpoint and keep callbacks inside the range.
        let tick = (value * scale).rounded() / scale
        let snapped = value <= minValue ? minValue : value >= maxValue ? maxValue
            : min(maxValue, max(minValue, tick))
        let adjusted = doubleValue != snapped
        if adjusted { doubleValue = snapped }
        changed(snapped)
        if adjusted { NSAccessibility.post(element: self, notification: .valueChanged) }
    }

    override func keyDown(with event: NSEvent) {
        guard let key = event.specialKey, event.modifierFlags.intersection([.control, .command, .option]).isEmpty,
              adjust(key) else { super.keyDown(with: event); return }
    }

    func adjust(_ key: NSEvent.SpecialKey) -> Bool {
        guard isEnabled else { return false }
        let rtl = userInterfaceLayoutDirection == .rightToLeft
        let increase: Bool
        switch key {
        case .upArrow: increase = true
        case .downArrow: increase = false
        case .rightArrow: increase = !rtl
        case .leftArrow: increase = rtl
        default: return false
        }
        // Step to the adjacent tick from a typed value or a partial last
        // step. Account for rounding when a decimal tick maps to a Double.
        let scale = 1 / step
        let tick = doubleValue * scale
        let next = increase ? floor(tick.nextUp) + 1 : ceil(tick.nextDown) - 1
        apply(next / scale)
        return true
    }

    override func accessibilityValue() -> Any? { doubleValue }
    override func accessibilityMinValue() -> Any? { minValue }
    override func accessibilityMaxValue() -> Any? { maxValue }
    override func accessibilityPerformIncrement() -> Bool { adjust(.upArrow) }
    override func accessibilityPerformDecrement() -> Bool { adjust(.downArrow) }
    override func setAccessibilityValue(_ value: Any?) {
        if let number = value as? NSNumber { apply(number.doubleValue) }
    }
    override func accessibilityValueDescription() -> String? {
        let digits = step < 1 ? 2...3 : 0...0
        let text = doubleValue.formatted(.number.precision(.fractionLength(digits)))
        return unit.isEmpty ? text : text + " " + unit
    }
}
