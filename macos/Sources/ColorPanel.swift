import SwiftUI
import UniformTypeIdentifiers
import ImageIO

private struct QColorExports: View {
    let output: QColorOutput
    @State private var job: Task<Void, Never>?
    @State private var saved: URL?
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                QCopyButton(text: output.hex, title: QLanguage.label(output.values.count == 1 ? "Copy HEX" : "Copy all HEX"))
                if output.values.count == 1 { QCopyButton(text: output.values[0].rgb, title: QLanguage.label("Copy RGB")) }
                QCopyButton(text: output.copyCSS, title: QLanguage.label("Copy CSS"))
                Spacer()
                Menu("Export") {
                    Button("CSS file") { export(.css) }
                    Button("HEX list (.txt)") { export(.txt) }
                }
                .fixedSize()
                .disabled(job != nil)
            }
            if let saved { ResultFile(url: saved) }
            if let issue { Text(issue).foregroundStyle(MacInk.problem).textSelection(.enabled) }
        }
        .fileOperation(.exporting, task: $job)
    }

    private func export(_ type: QColorOutput.Format) {
        guard job == nil else { return }
        job = QFileJobs.start {
            defer { job = nil }
            saved = nil
            issue = nil
            do {
                saved = try await output.write(type)
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }
}

private struct QColorSwatch: View {
    let value: QColorRGB
    var detail: String? = nil
    @State private var copied = false

    var body: some View {
        Button {
            copied = Q.copy(value.hex)
        } label: {
            HStack {
                Text(copied ? String(localized: "Copied") : value.hex).font(.system(.body, design: .monospaced).weight(.medium))
                if let detail {
                    Spacer()
                    Text(detail).font(.callout)
                }
            }
            .foregroundStyle(value.labelInk.color)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: detail == nil ? 50 : 28)
            .background(value.color)
            .overlay(RoundedRectangle(cornerRadius: detail == nil ? 8 : 0).strokeBorder(.primary.opacity(0.12)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Copy \(value.hex)")
        .accessibilityLabel("Copy \(value.hex) \(detail ?? "")")
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.4))
            if !Task.isCancelled { copied = false }
        }
    }
}

private struct QColorInput: View {
    let title: String
    @Binding var text: String

    private var picker: Binding<Color> {
        Binding(get: { QColorRGB(text)?.color ?? .black }, set: {
            if let value = QColorRGB($0) { text = value.hex }
        })
    }

    private var copyTitle: String {
        switch title {
        case "Base color": String(localized: "Copy base color HEX")
        case "Start color": String(localized: "Copy start color HEX")
        case "End color": String(localized: "Copy end color HEX")
        case "Background": String(localized: "Copy background HEX")
        default: String(localized: "Copy text HEX")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(QLanguage.label(title)).font(.headline)
            HStack(spacing: 8) {
                ColorPicker(QLanguage.label(title), selection: picker, supportsOpacity: false)
                    .labelsHidden()
                    .controlSize(.large)
                TextField("HEX or RGB", text: $text)
                    .font(.system(.body, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(String(localized: "\(QLanguage.label(title)) HEX or RGB"))
                QCopyButton(text: QColorRGB(text)?.hex ?? "", title: copyTitle)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(QColorRGB(text) == nil)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ColorPanel: View {
    let id: String
    @State private var first: String
    @State private var second = "#0C0C10"
    @State private var angle = 135.0

    init(id: String) {
        self.id = id
        _first = State(initialValue: id == "color" ? "#88CCFF" : "#85BCFF")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if id == "finder" || id == "palette" {
                QColorImagePanel(paletteOnly: id == "palette")
            } else {
                let paired = id == "gradient" || id == "contrast"
                HStack(alignment: .bottom, spacing: 16) {
                    QColorInput(title: paired ? (id == "gradient" ? "Start color" : "Text") : "Base color",
                                text: $first)
                    if paired {
                        Button {
                            (first, second) = (second, first)
                        } label: {
                            Label("Swap colors", systemImage: "arrow.left.arrow.right")
                        }
                        .labelStyle(.iconOnly)
                        .help("Swap colors")
                        QColorInput(title: id == "gradient" ? "End color" : "Background", text: $second)
                    }
                }
                if let a = QColorRGB(first), let b = QColorRGB(second) {
                    switch id {
                    case "contrast": contrast(a, b)
                    case "gradient": gradient(a, b)
                    case "shades": shades(a)
                    default: picker(a)
                    }
                } else {
                    Label("Enter a HEX color such as #88CCFF or three RGB values from 0 to 255.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(MacInk.hint)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func picker(_ color: QColorRGB) -> some View {
        let output = QColorOutput.color(color)
        return VStack(alignment: .leading, spacing: 16) {
            Text("Enter HEX or RGB, select a color, or adjust the red, green and blue channels.")
                .foregroundStyle(MacInk.hint)
            VStack(spacing: 8) {
                Text(color.hex).font(.system(size: 32, weight: .semibold, design: .monospaced))
                Text(color.rgb).font(.system(.body, design: .monospaced))
            }
            .foregroundStyle(color.labelInk.color)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, minHeight: 140)
            .background(color.color, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.12)))
            VStack(spacing: 12) {
                channel("Red", color, \.red)
                channel("Green", color, \.green)
                channel("Blue", color, \.blue)
            }
            QColorExports(output: output).id(output.css)
        }
    }

    private func channel(_ title: String, _ color: QColorRGB, _ path: WritableKeyPath<QColorRGB, UInt8>) -> some View {
        let value = Binding<Double>(get: { Double(color[keyPath: path]) }, set: { v in
            var adjusted = QColorRGB(first) ?? color
            adjusted[keyPath: path] = UInt8(clamping: Int(v.rounded()))
            first = adjusted.hex
        })
        return HStack {
            Text(QLanguage.label(title)).frame(width: 50, alignment: .leading)
            Slider(value: value, in: 0...255).accessibilityLabel(QLanguage.label(title))
            Text(String(color[keyPath: path])).monospacedDigit().frame(width: 34, alignment: .trailing)
            Stepper(QLanguage.label(title), value: value, in: 0...255).labelsHidden()
        }
    }

    private func shades(_ color: QColorRGB) -> some View {
        let output = QColorOutput.shades(color)
        let colors = output.values
        return VStack(alignment: .leading, spacing: 14) {
            Text("Click a shade to copy its HEX value.").foregroundStyle(MacInk.hint)
            VStack(spacing: 0) {
                ForEach(colors.indices, id: \.self) { i in
                    let percent = Int((Double(abs(i - 5)) * 100 / 6).rounded())
                    let label = i == 5 ? String(localized: "Base color")
                        : i < 5 ? String(localized: "\(percent)% black") : String(localized: "\(percent)% white")
                    QColorSwatch(value: colors[i], detail: label).id(colors[i].hex)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9))
            QColorExports(output: output).id(output.css)
        }
    }

    private func gradient(_ start: QColorRGB, _ end: QColorRGB) -> some View {
        let output = QColorOutput.gradient(start, end, angle: Int(angle))
        return VStack(alignment: .leading, spacing: 16) {
            QColorGradientPreview(start: start, end: end, angle: angle)
            .frame(height: 208)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.12)))
            .accessibilityLabel("Gradient from \(start.hex) to \(end.hex) at \(Int(angle)) degrees")
            HStack(spacing: 12) {
                Text("Angle")
                Slider(value: Binding(get: { angle }, set: { angle = $0.rounded() }), in: 0...360)
                    .accessibilityLabel("Angle")
                Text("\(Int(angle))°").monospacedDigit().frame(width: 45, alignment: .trailing)
                Stepper("Angle in degrees", value: $angle, in: 0...360).labelsHidden()
            }
            Text(output.copyCSS)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
            QColorExports(output: output).id(output.css)
        }
    }

    private func contrast(_ text: QColorRGB, _ background: QColorRGB) -> some View {
        let ratio = QColorContrast(text, background)
        let formatted = ratio.display(in: .current)
        let output = QColorOutput.contrast(text, background)
        return VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 8) {
                Text("Aa").font(.system(size: 66, weight: .semibold))
                Text("The quick brown fox jumps over the lazy dog.").font(.system(size: 16))
            }
            .foregroundStyle(text.color)
            .frame(maxWidth: .infinity, minHeight: 158)
            .background(background.color, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.12)))
            HStack {
                Text(formatted).font(.title2.monospacedDigit().weight(.semibold))
                Text("Contrast ratio").foregroundStyle(MacInk.hint)
                Spacer()
                QCopyButton(text: formatted, title: QLanguage.label("Copy ratio"))
            }
            GroupBox {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                    GridRow {
                        Text("WCAG").frame(maxWidth: .infinity, alignment: .leading)
                        Text("AA").frame(maxWidth: .infinity, alignment: .leading)
                        Text("AAA").frame(maxWidth: .infinity, alignment: .leading)
                    }.font(.headline)
                    GridRow {
                        Text("Normal text")
                        check(ratio, 4.5)
                        check(ratio, 7)
                    }
                    GridRow {
                        Text("Large text")
                        check(ratio, 3)
                        check(ratio, 4.5)
                    }
                }.padding(8)
            }
            QColorExports(output: output).id(output.css)
        }
    }

    private func check(_ ratio: QColorContrast, _ minimum: Double) -> some View {
        let passes = ratio.passes(minimum)
        return HStack(spacing: 5) {
            Label(QLanguage.label(passes ? "Pass" : "Fail"), systemImage: passes ? "checkmark.circle" : "xmark.circle")
            Text(String(format: "(%g:1)", minimum)).foregroundStyle(MacInk.hint)
        }
    }
}

private struct QColorImagePanel: View {
    let paletteOnly: Bool
    @State private var source: URL?
    @State private var request = UUID()
    @State private var photo: QColorPhoto?
    @State private var issue: String?
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 10) {
                Button("Choose photo…", systemImage: "photo") {
                    Q.pickFile([.image]) { load($0) }
                }
                .buttonStyle(.borderedProminent)
                if let source {
                    Text(source.lastPathComponent).lineLimit(1).truncationMode(.middle).help(source.path)
                    Spacer(minLength: 0)
                    if let photo {
                        Text("\(photo.width) × \(photo.height) px").foregroundStyle(MacInk.hint).fixedSize()
                    }
                    Button("Remove photo", systemImage: "xmark.circle") { load(nil) }
                        .buttonStyle(.borderless)
                        .labelStyle(.iconOnly)
                        .help("Remove photo")
                }
            }
            if let photo {
                if paletteOnly {
                    palette(photo)
                } else {
                    QColorFinder(photo: photo).id(request)
                }
            } else if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(MacInk.problem)
            } else if source != nil {
                ProgressView("Reading photo…").frame(maxWidth: .infinity, minHeight: 160)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: paletteOnly ? "paintpalette" : "eyedropper").font(.largeTitle)
                    Text("Drop a photo here").font(.headline)
                    Text(QLanguage.label(paletteOnly
                         ? "Extract up to 12 colors from the first frame."
                         : "Inspect a photo at full resolution and copy sRGB values."))
                }
                .foregroundStyle(MacInk.hint)
                .frame(maxWidth: .infinity, minHeight: 182)
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(
                    .secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [6, 4])))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL else { return false }
            load(url)
            return true
        } isTargeted: { targeted = $0 }
        .task(id: request) {
            guard let source else { return }
            do {
                let read = try await QColorPhoto.read(source, paletteOnly: paletteOnly)
                if !Task.isCancelled { photo = read }
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }

    private func load(_ url: URL?) {
        photo = nil
        issue = nil
        source = url
        request = UUID()
    }

    @ViewBuilder private func palette(_ photo: QColorPhoto) -> some View {
        Image(decorative: photo.image, scale: 1)
            .resizable().scaledToFit()
            .frame(maxWidth: .infinity)
            // Leave room for the picker, two rows and the export controls.
            .containerRelativeFrame(.vertical) { height, _ in min(404, max(168, height - 302)) }
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        if photo.palette.isEmpty {
            Text("No visible colors found. Choose a photo with less transparency.").foregroundStyle(MacInk.hint)
        } else {
            Text("Most common colors first. Click a swatch to copy its HEX value.").foregroundStyle(MacInk.hint)
            // Twelve swatches fit as two even rows, including at the minimum window width.
            let count = photo.palette.count
            let columns = count <= 6 ? count : (count + 1) / 2
            let swatch = GridItem(.flexible(minimum: 90), spacing: 8)
            LazyVGrid(columns: Array(repeating: swatch, count: columns), spacing: 8) {
                ForEach(photo.palette, id: \.hex) { color in
                    QColorSwatch(value: color).clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            QColorExports(output: .palette(photo.palette))
        }
    }
}

private struct QColorFinder: View {
    let photo: QColorPhoto
    @Environment(\.displayScale) private var displayScale
    @State private var x: Int
    @State private var y: Int
    @State private var center: CGPoint?
    @State private var zoom: CGFloat?
    @GestureState private var pan = CGSize.zero
    @GestureState private var pinch: CGFloat = 1
    @FocusState private var focused: Bool

    init(photo: QColorPhoto) {
        self.photo = photo
        _x = State(initialValue: photo.width / 2)
        _y = State(initialValue: photo.height / 2)
    }

    private var selected: CGPoint { CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Click a pixel, then use the arrow keys to fine-tune. Pinch to zoom and drag to pan.")
                .foregroundStyle(MacInk.hint)
            GeometryReader { proxy in
                let size = CGSize(width: photo.width, height: photo.height)
                let canvas = CGSize(width: max(1, proxy.size.width), height: 254)
                let base = QColorViewport(image: size, canvas: canvas, zoom: zoom, center: center,
                                          displayScale: displayScale)
                let view = QColorViewport(image: size, canvas: canvas, zoom: base.scale * pinch,
                                          center: base.panned(by: pan), displayScale: displayScale)
                VStack(spacing: 12) {
                    picture(view, base: base)
                    HStack(spacing: 8) {
                        axis("X", value: $x, limit: photo.width)
                        axis("Y", value: $y, limit: photo.height)
                        Spacer(minLength: 0)
                        Button { scale(view, to: view.scale / 2) } label: { Image(systemName: "minus").frame(width: 14, height: 14) }
                            .help("Zoom out").accessibilityLabel("Zoom out").disabled(view.scale <= view.minimum)
                        Button("Fit") { zoom = nil; center = nil }
                        Button("1:1") { scale(view, to: view.actualSize) }
                            .help("Show one image pixel per display pixel")
                            .accessibilityLabel("Actual pixel size")
                            .disabled(view.scale == view.actualSize)
                        Button { scale(view, to: view.scale * 2) } label: { Image(systemName: "plus").frame(width: 14, height: 14) }
                            .help("Zoom in").accessibilityLabel("Zoom in").disabled(view.scale >= view.maximum)
                        Text(Double(view.physicalScale).formatted(.percent.precision(.fractionLength(0))))
                            .monospacedDigit().foregroundStyle(MacInk.hint).frame(minWidth: 55, alignment: .trailing)
                    }
                }
            }
            .frame(height: 294)
            if let pixel = photo.sample(x: x, y: y) {
                readout(pixel)
            }
        }
    }

    private func picture(_ view: QColorViewport, base: QColorViewport) -> some View {
        ZStack(alignment: .topLeading) {
            if let tile = photo.crop(view.crop) {
                checkerboard
                    .frame(width: view.frame.width, height: view.frame.height)
                    .position(x: view.frame.midX, y: view.frame.midY)
                QColorImageTile(image: tile, orientation: photo.orientation, viewport: view)
                if view.scale >= 12 {
                    grid(view.scale)
                        .frame(width: view.frame.width, height: view.frame.height)
                        .position(x: view.frame.midX, y: view.frame.midY)
                }
            }
            Circle().stroke(.black, lineWidth: 4)
                .overlay(Circle().stroke(.white, lineWidth: 2))
                .frame(width: max(12, view.scale * 0.8), height: max(12, view.scale * 0.8))
                .position(view.position(x: x, y: y))
                .allowsHitTesting(false)
        }
        .frame(width: view.canvas.width, height: view.canvas.height, alignment: .topLeading)
        .background(.quaternary.opacity(0.5))
        .clipped()
        .contentShape(Rectangle())
        .focusable()
        .focused($focused)
        .accessibilityLabel("Photo pixel selection")
        .accessibilityValue("X \(x), Y \(y)")
        .accessibilityHint("Move by one pixel using the arrow keys.")
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            switch press.key {
            case .leftArrow: x = max(0, x - 1)
            case .rightArrow: x = min(photo.width - 1, x + 1)
            case .upArrow: y = max(0, y - 1)
            case .downArrow: y = min(photo.height - 1, y + 1)
            default: return .ignored
            }
            if !view.visible.contains(selected) { center = selected }
            return .handled
        }
        .onTapGesture(coordinateSpace: .local) { point in
            if let pixel = view.pixel(at: point) {
                x = min(pixel.x, photo.width - 1)
                y = min(pixel.y, photo.height - 1)
                focused = true
            }
        }
        .simultaneousGesture(DragGesture(minimumDistance: 3)
            .updating($pan) { event, state, _ in state = event.translation }
            .onEnded { event in center = base.panned(by: event.translation) })
        .simultaneousGesture(MagnifyGesture()
            .updating($pinch) { event, state, _ in state = event.magnification }
            .onEnded { event in
                zoom = max(base.minimum, min(base.maximum, base.scale * event.magnification))
                center = base.panned(by: .zero)
            })
    }

    private var checkerboard: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
            var squares = Path()
            for row in 0..<Int(ceil(size.height / 8)) {
                for col in stride(from: row % 2, to: Int(ceil(size.width / 8)), by: 2) {
                    squares.addRect(CGRect(x: col * 8, y: row * 8, width: 8, height: 8))
                }
            }
            context.fill(squares, with: .color(.black.opacity(0.14)))
        }
    }

    private func grid(_ step: CGFloat) -> some View {
        Canvas { context, size in
            var lines = Path()
            for x in stride(from: step, to: size.width, by: step) {
                lines.move(to: CGPoint(x: x, y: 0))
                lines.addLine(to: CGPoint(x: x, y: size.height))
            }
            for y in stride(from: step, to: size.height, by: step) {
                lines.move(to: CGPoint(x: 0, y: y))
                lines.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(lines, with: .color(.black.opacity(0.22)), lineWidth: 0.6)
        }.allowsHitTesting(false)
    }

    private func scale(_ view: QColorViewport, to target: CGFloat) {
        zoom = max(view.minimum, min(view.maximum, target))
        center = selected
        focused = true
    }

    private func axis(_ title: String, value: Binding<Int>, limit: Int) -> some View {
        let bounded = Binding<Int>(get: { value.wrappedValue }, set: {
            value.wrappedValue = min(limit - 1, max(0, $0))
            center = selected
        })
        return HStack(spacing: 5) {
            Text(title).foregroundStyle(MacInk.hint).fixedSize()
            TextField(title, value: bounded, format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder)
                .monospacedDigit().frame(width: 68)
                .help("From 0 to \(limit - 1)")
            Stepper(title, value: bounded, in: 0...(limit - 1)).labelsHidden()
        }.fixedSize()
    }

    private func readout(_ pixel: QColorPixel) -> some View {
        let value = pixel.rgb
        return GroupBox {
            HStack(spacing: 10) {
                Rectangle().fill(value.color.opacity(Double(pixel.alpha)/255))
                    .background { checkerboard }
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.primary.opacity(0.18)))
                VStack(alignment: .leading, spacing: 4) {
                    Text(value.hex).font(.system(.title3, design: .monospaced).weight(.medium))
                    Text("\(value.rgb) · \(pixel.opacity(in: .current)) opacity").foregroundStyle(MacInk.hint).font(.callout)
                }.textSelection(.enabled)
                Spacer(minLength: 0)
                QCopyButton(text: value.hex, title: QLanguage.label("HEX"))
                QCopyButton(text: value.rgb, title: QLanguage.label("RGB"))
                if pixel.alpha != 255 {
                    QCopyButton(text: pixel.hexa, title: QLanguage.label("HEXA"))
                }
            }
            .padding(6)
        }
    }
}
