import SwiftUI
import UniformTypeIdentifiers

// Keep Mac-specific guidance next to the operation. Choices, ranges and
// defaults are the same ones the renderer validates from the catalog.
private extension MacTool {
    var pictureTitle: String {
        switch pictureOperation {
        case .resize: String(localized: "Longest edge")
        case .crop: String(localized: "Aspect ratio")
        case .effects: String(localized: "Filter")
        case .blur: String(localized: "Blur")
        case .jpeg: String(localized: "Quality")
        case .pixel: String(localized: "Block size")
        case .sharpen: String(localized: "Strength")
        case .avatar: String(localized: "Diameter")
        case .border: String(localized: "Width")
        default: label ?? ""
        }
    }

    var pictureHint: String {
        switch pictureOperation {
        case .cutout: String(localized: "Your photo stays on this Mac. A distinct subject works best.")
        case .convert: String(localized: "PNG and WebP preserve transparency. JPG fills transparent areas with white.")
        case .jpeg: String(localized: "Lower quality usually makes a smaller file. Transparent areas turn white.")
        case .avatar: String(localized: "Place a circular crop at the center and leave the corners transparent.")
        case .border: String(localized: "Add a white margin on all four sides and fill transparent areas with white.")
        default: hint ?? ""
        }
    }

    func pictureLabel(_ key: String) -> String {
        if pictureOperation == .rotate && key == "left" { return String(localized: "90° left") }
        if pictureOperation == .rotate && key == "right" { return String(localized: "90° right") }
        return options?[key] ?? key
    }
}

struct PicturePanel: View {
    let tool: MacTool
    private var operation: PictureOperation? { tool.pictureOperation }
    private static let renderer = PictureRenderer()

    private struct Selection: Equatable {
        let url: URL
        let token = UUID()
    }
    private struct Request: Equatable {
        let selection: Selection
        let option: String
    }
    private struct DetailRequest: Equatable {
        let job: Request
        let focus: CGPoint
    }

    @State private var choice: String
    @State private var settingChanged = false
    @State private var selection: Selection?
    @State private var original: PictureAsset?
    @State private var draft: PictureDraft?
    @State private var backdrop = PictureBackdrop.tiles
    @State private var focus: CGPoint?
    @State private var detail: PictureDetail?
    @State private var detailError: String?
    @State private var failure: String?
    @State private var saved: URL?
    @State private var saveJob: Task<Void, Never>?
    private var saving: Bool { saveJob != nil }
    @State private var targeted = false

    init(tool: MacTool) {
        self.tool = tool
        _choice = State(initialValue: tool.opt ?? "")
    }

    private var valid: Bool { tool.acceptsPictureOption(choice) }
    private var request: Request? {
        guard valid, original != nil, let selection else { return nil }
        return Request(selection: selection, option: choice)
    }
    private var canInspect: Bool {
        guard original?.canMagnify == true else { return false }
        switch operation {
        case .jpeg, .blur, .sharpen, .pixel, .effects, .cutout, .convert: return true
        default: return false
        }
    }
    private var detailRequest: DetailRequest? {
        guard canInspect, let focus, let request, draft != nil else { return nil }
        return DetailRequest(job: request, focus: focus)
    }
    private var action: String {
        switch operation {
        case .jpeg: return String(localized: "Save JPG")
        case .cutout: return String(localized: "Save transparent PNG")
        case .convert: return String(localized: "Save \(choice == "webp" ? "WebP" : choice.uppercased())")
        default: return String(localized: "Save PNG")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            input
                .disabled(saving)
                .overlay {
                    if targeted {
                        RoundedRectangle(cornerRadius: 10).stroke(.tint, lineWidth: 2)
                            .allowsHitTesting(false)
                    }
                }
                .dropDestination(for: URL.self) { urls, _ in
                    guard !saving, urls.count == 1, let url = urls.first, url.isFileURL else { return false }
                    select(url)
                    return true
                } isTargeted: { hovering in
                    targeted = hovering && !saving
                }
            if operation != nil {
                controls.disabled(saving)
                HStack(spacing: 12) {
                    Button(action) {
                        guard !saving else { return }
                        saveJob = QFileJobs.start { await save() }
                    }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(saving || draft == nil || !valid)
                    if saving {
                        ProgressView().controlSize(.small)
                        Text("Saving…").foregroundStyle(MacInk.hint)
                    } else {
                        Text("Saves a copy. The original stays untouched.").font(.callout).foregroundStyle(MacInk.hint)
                    }
                }
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(MacInk.warning).textSelection(.enabled)
            }
            if let saved { ResultFile(url: saved) }
        }
        .task(id: selection) { await load(selection) }
        .task(id: request) { await preview(request) }
        .task(id: detailRequest) { await inspectArea(detailRequest) }
        .fileOperation(.exporting, task: $saveJob)
    }

    @ViewBuilder private var input: some View {
        if let selection {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "photo").foregroundStyle(MacInk.hint)
                        Text(selection.url.lastPathComponent).fontWeight(.medium)
                            .lineLimit(1).truncationMode(.middle).help(selection.url.path)
                        Spacer(minLength: 4)
                        if let original, original.hasAlpha || operation == .cutout || operation == .avatar {
                            Picker("Preview background", selection: $backdrop) {
                                Text("Checkerboard").tag(PictureBackdrop.tiles)
                                Text("On white").tag(PictureBackdrop.white)
                                Text("On black").tag(PictureBackdrop.black)
                            }
                            .labelsHidden().fixedSize()
                            .help("Check transparent edges. The saved image stays the same.")
                        }
                        Button("Change…", action: choose)
                        Button { select(nil) } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(MacInk.hint)
                            .accessibilityLabel("Remove selected image")
                    }
                    if let original {
                        Divider()
                        if operation == nil {
                            information(original)
                        } else {
                            HStack(alignment: .top, spacing: 16) {
                                thumbnail(original, title: String(localized: "Original"), area: detail?.original)
                                if let draft {
                                    thumbnail(draft.preview, title: String(localized: "Preview"), area: detail?.preview)
                                } else {
                                    VStack(spacing: 8) {
                                        if valid && failure == nil {
                                            ProgressView().controlSize(.small)
                                            Text(operation == .cutout ? String(localized: "Finding the subject…") : String(localized: "Preparing preview…"))
                                        } else {
                                            Text(valid ? String(localized: "Preview unavailable") : String(localized: "Enter a valid size"))
                                        }
                                    }
                                    .font(.callout).foregroundStyle(MacInk.hint)
                                    .frame(maxWidth: .infinity, minHeight: 178)
                                }
                            }
                            comparisonControls(original)
                            if original.frames > 1 {
                                Text("This image has \(original.frames) frames. Only the first frame will be saved.")
                                    .font(.callout).foregroundStyle(MacInk.hint)
                            }
                            if (original.depth ?? 8) > 8 {
                                Text("The copy uses 8 bits per channel. Some color detail may be lost.")
                                    .font(.callout).foregroundStyle(MacInk.hint)
                            }
                            if original.thumbnail.colorSpace?.isWideGamutRGB == true {
                                Text(choice == "webp"
                                     ? String(localized: "WebP converts wide colors to sRGB.")
                                     : String(localized: "Wide colors are exported in Display P3."))
                                    .font(.callout).foregroundStyle(MacInk.hint)
                            }
                            if choice == "webp" && max(original.width, original.height) == 16_384 {
                                Text("Some apps cannot display WebP at 16,384 px. Resize first for wider compatibility.")
                                    .font(.callout).foregroundStyle(MacInk.hint)
                            }
                        }
                    } else if failure == nil {
                        ProgressView("Opening image…").controlSize(.small)
                            .frame(maxWidth: .infinity, minHeight: 130)
                    }
                }
                .padding(8)
            }
        } else {
            Button(action: choose) {
                VStack(spacing: 9) {
                    Image(systemName: "photo.badge.plus")
                        .font(.system(size: 28, weight: .medium)).foregroundStyle(.tint)
                    Text("Choose or drop an image").font(.headline)
                    Text("PNG, JPG, HEIC, WebP, BMP, GIF or TIFF").font(.callout).foregroundStyle(MacInk.hint)
                }
                .frame(maxWidth: .infinity, minHeight: operation == nil ? 260 : 170)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary.opacity(0.4), style: StrokeStyle(dash: [5, 4]))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func information(_ asset: PictureAsset) -> some View {
        HStack(spacing: 18) {
            PictureThumbnail(image: asset.thumbnail, backdrop: backdrop).frame(maxWidth: .infinity).frame(height: 228)
                .accessibilityLabel("Selected image")
            VStack(alignment: .leading, spacing: 12) {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
                    ForEach(asset.details, id: \.name) { row in
                        GridRow {
                            Text(row.name).foregroundStyle(MacInk.hint)
                            Text(row.value).lineLimit(2).help(row.value)
                        }
                    }
                }
                .textSelection(.enabled)
                QCopyButton(text: asset.details.map { "\($0.name)\t\($0.value)" }.joined(separator: "\n"),
                            title: String(localized: "Copy details"))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func comparisonControls(_ original: PictureAsset) -> some View {
        if canInspect || operation == .jpeg {
            HStack(spacing: 10) {
                if canInspect {
                    Button(focus == nil ? String(localized: "Compare detail") : String(localized: "Fit images")) {
                        inspectPoint(focus == nil ? CGPoint(x: 0.5, y: 0.5) : nil)
                    }
                    .disabled(draft == nil && focus == nil)
                    .controlSize(.small)
                    if let focus, draft != nil {
                        ControlGroup {
                            moveDetail("Move left", "arrow.left", .leftArrow, original.movedFocus(from: focus, x: -1, y: 0))
                            moveDetail("Move right", "arrow.right", .rightArrow, original.movedFocus(from: focus, x: 1, y: 0))
                            moveDetail("Move up", "arrow.up", .upArrow, original.movedFocus(from: focus, x: 0, y: -1))
                            moveDetail("Move down", "arrow.down", .downArrow, original.movedFocus(from: focus, x: 0, y: 1))
                        }
                        .fixedSize().controlSize(.small).labelStyle(.iconOnly)
                        .help("Move both views with Option and the arrow keys.")
                    }
                    if let detail {
                        Text("Same \(detail.original.width) × \(detail.original.height) px area")
                    } else if focus != nil && draft != nil {
                        ProgressView().controlSize(.small)
                        Text("Loading detail…")
                    } else {
                        Text("Click either image to inspect a point.")
                    }
                }
                Spacer(minLength: 0)
                if operation == .jpeg, let draft, let change = draft.sizeChange(from: original) {
                    Text(change).fontWeight(.medium)
                        .foregroundStyle(draft.bytes.count > original.byteCount ? MacInk.warning : .plain(.primary))
                }
            }
            .font(.callout).foregroundStyle(MacInk.hint)
            if let detailError { Text(detailError).font(.callout).foregroundStyle(MacInk.warning) }
        }
    }

    private func moveDetail(_ title: LocalizedStringKey, _ symbol: String,
                            _ key: KeyEquivalent, _ point: CGPoint?) -> some View {
        Button {
            if let point { focus = point }
        } label: {
            Label(title, systemImage: symbol)
        }
        .disabled(point == nil)
        .keyboardShortcut(key, modifiers: .option)
    }

    private func thumbnail(_ asset: PictureAsset, title: String, area: CGImage?) -> some View {
        VStack(spacing: 7) {
            PictureThumbnail(image: area ?? asset.thumbnail, backdrop: backdrop, enlarged: area != nil)
                .overlay {
                    if canInspect, area == nil, draft != nil {
                        GeometryReader { proxy in
                            Color.clear.contentShape(Rectangle()).onTapGesture { location in
                                inspectPoint(CGPoint(x: location.x / max(1, proxy.size.width),
                                                     y: location.y / max(1, proxy.size.height)))
                            }
                        }
                    }
                }
                .frame(height: 154).accessibilityLabel(title)
            Text(title).fontWeight(.medium)
            Text("\(asset.dimensions)  ·  \(asset.fileSize)")
                .font(.caption).monospacedDigit().foregroundStyle(MacInk.hint)
        }
        .frame(maxWidth: .infinity)
    }

    private var controls: some View {
        let binding = Binding(get: { choice }, set: { value in
            guard value != choice else { return }
            choice = value
            settingChanged = true
            draft = nil
            inspectPoint(canInspect ? focus : nil)
            saved = nil
            if original != nil { failure = nil }
        })
        return VStack(alignment: .leading, spacing: 8) {
            if operation == .resize {
                HStack(spacing: 8) {
                    Text(tool.pictureTitle).fontWeight(.medium)
                    TextField(tool.opt ?? "", text: binding)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 92)
                        .accessibilityLabel("Longest edge in pixels")
                    Text("px").foregroundStyle(MacInk.hint)
                    Spacer()
                    ForEach(["720", "1080", "1920"].filter(tool.accepts), id: \.self) { preset in
                        Button(preset) { binding.wrappedValue = preset }
                    }
                }
                if !valid, let range = tool.range {
                    Text("Enter a whole number from \(Int(range.lowerBound)) to \(Int(range.upperBound)) px.").foregroundStyle(MacInk.warning)
                }
            } else if tool.options != nil {
                Text(tool.pictureTitle).fontWeight(.medium)
                Picker(tool.pictureTitle, selection: binding) {
                    ForEach(tool.keys, id: \.self) { value in
                        Text(tool.pictureLabel(value)).tag(value)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
            Text(tool.pictureHint).font(.callout).foregroundStyle(MacInk.hint)
        }
    }

    private func choose() {
        Q.pickFile([.image]) { select($0) }
    }

    private func select(_ url: URL?) {
        selection = url.map { Selection(url: $0) }
        settingChanged = false
        original = nil
        draft = nil
        inspectPoint(nil)
        saved = nil
        failure = nil
    }

    private func inspectPoint(_ point: CGPoint?) {
        focus = point
        detail = nil
        detailError = nil
    }

    private func inspectArea(_ key: DetailRequest?) async {
        guard let key, let draft else { return }
        do {
            // While an arrow is held, retain the last pair and coalesce expensive decodes.
            if detail != nil { try await Task.sleep(for: .milliseconds(90)) }
            let pair = try await Self.renderer.detail(key.job.selection.url, draft: draft, focus: key.focus)
            guard !Task.isCancelled, detailRequest == key else { return }
            detail = pair
        } catch {
            guard !Task.isCancelled, detailRequest == key else { return }
            inspectPoint(nil)
            detailError = error.localizedDescription
        }
    }

    private func load(_ selected: Selection?) async {
        guard let selected else { return }
        do {
            let asset = try await Self.renderer.inspect(selected.url)
            guard !Task.isCancelled, selection == selected else { return }
            original = asset
        } catch {
            if !Task.isCancelled, selection == selected { failure = error.localizedDescription }
        }
    }

    private func preview(_ job: Request?) async {
        guard let job, let original else { return }
        do {
            // Start immediately for a new file. Coalesce successive edits before an expensive full render.
            if settingChanged { try await Task.sleep(for: .milliseconds(operation == .resize ? 300 : 200)) }
            let output = try await Self.renderer.render(job.selection.url, tool: tool.id, option: job.option,
                                                        matching: original.revision)
            guard !Task.isCancelled, request == job else { return }
            draft = output
        } catch {
            if !Task.isCancelled, request == job { failure = error.localizedDescription }
        }
    }

    private func save() async {
        defer { saveJob = nil }
        guard let draft, let selection else { return }
        failure = nil
        saved = nil
        do {
            let stem = selection.url.deletingPathExtension().lastPathComponent
            let url = try await Self.renderer.save(draft, stem: "\(stem) - \(tool.id)")
            if !Task.isCancelled { saved = url }
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}

private enum PictureBackdrop { case tiles, white, black }

private struct PictureThumbnail: View {
    let image: CGImage
    let backdrop: PictureBackdrop
    var enlarged = false

    var body: some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(enlarged ? .none : .high)
            .scaledToFit()
            .background {
                switch backdrop {
                case .white: Color.white
                case .black: Color.black
                case .tiles: checkerboard
                }
            }
            .accessibilityElement(children: .ignore)
    }

    private var checkerboard: some View {
        Canvas { context, size in
            let step: CGFloat = 9
            var tiles = Path()
            for row in 0..<Int(ceil(size.height / step)) {
                for column in stride(from: row % 2, to: Int(ceil(size.width / step)), by: 2) {
                    tiles.addRect(CGRect(x: CGFloat(column) * step, y: CGFloat(row) * step,
                                         width: step, height: step))
                }
            }
            context.fill(tiles, with: .color(.secondary.opacity(0.22)))
        }
        .background(.secondary.opacity(0.08))
        .clipped()
    }
}
