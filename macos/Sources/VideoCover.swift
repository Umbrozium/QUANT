import SwiftUI

/// Rectangles use the upright picture's coordinates, with the origin at top left.
/// The same normalized coordinates apply to every frame of the exported video.
struct VideoCover: Equatable {
    static let limit = 8
    private static let minimum = 0.001

    var blur = false
    private(set) var areas: [CGRect] = []
    private(set) var selected: Int?

    private enum Drag: Equatable {
        case create(Int, CGPoint)
        case move(Int, CGPoint, CGRect)
        case resize(Int, CGRect)
    }
    private var drag: Drag?
    var isDragging: Bool { drag != nil }

    enum Edge: String, CaseIterable {
        case left, top, right, bottom

        var title: String {
            switch self {
            case .left: return String(localized: "Left")
            case .top: return String(localized: "Top")
            case .right: return String(localized: "Right")
            case .bottom: return String(localized: "Bottom")
            }
        }
    }

    private static func normalized(_ point: CGPoint, in size: CGSize) -> CGPoint? {
        guard size.width > 0, size.height > 0, point.x.isFinite, point.y.isFinite else { return nil }
        return CGPoint(x: min(1, max(0, point.x / size.width)),
                       y: min(1, max(0, point.y / size.height)))
    }

    mutating func begin(at point: CGPoint, in size: CGSize) {
        guard drag == nil, CGRect(origin: .zero, size: size).contains(point),
              let p = Self.normalized(point, in: size) else { return }
        // Prefer the topmost area and its resize handle when areas overlap.
        for index in areas.indices.reversed() {
            let rect = areas[index]
            let corner = CGPoint(x: rect.maxX * size.width, y: rect.maxY * size.height)
            if hypot(point.x - corner.x, point.y - corner.y) <= 12 {
                selected = index
                drag = .resize(index, rect)
                return
            }
            if rect.contains(p) {
                selected = index
                drag = .move(index, p, rect)
                return
            }
        }
        guard areas.count < Self.limit else { return }
        selected = nil
        drag = .create(areas.count, p)
    }

    mutating func change(to point: CGPoint, in size: CGSize) {
        guard let drag, let p = Self.normalized(point, in: size) else { return }
        switch drag {
        case .create(let index, let origin):
            let rect = CGRect(x: min(origin.x, p.x), y: min(origin.y, p.y),
                              width: abs(origin.x - p.x), height: abs(origin.y - p.y))
            // A small accidental click should never become a cover.
            guard rect.width >= Self.minimum, rect.height >= Self.minimum,
                  rect.width * size.width >= 3, rect.height * size.height >= 3 else {
                if areas.indices.contains(index) { areas.remove(at: index) }
                selected = nil
                return
            }
            if areas.indices.contains(index) { areas[index] = rect }
            else if index == areas.count { areas.append(rect) }
            selected = index
        case .move(let index, let origin, let before):
            guard areas.indices.contains(index) else { return }
            let x = min(1 - before.width, max(0, before.minX + p.x - origin.x))
            let y = min(1 - before.height, max(0, before.minY + p.y - origin.y))
            areas[index] = CGRect(origin: CGPoint(x: x, y: y), size: before.size)
        case .resize(let index, let before):
            guard areas.indices.contains(index) else { return }
            let right = min(1, max(before.minX + Self.minimum, p.x))
            let bottom = min(1, max(before.minY + Self.minimum, p.y))
            areas[index] = CGRect(x: before.minX, y: before.minY,
                                  width: right - before.minX, height: bottom - before.minY)
        }
    }

    mutating func end() { drag = nil }

    mutating func add() {
        guard !isDragging, areas.count < Self.limit else { return }
        let offset = CGFloat(areas.count)
        areas.append(CGRect(x: 0.30 + (offset.truncatingRemainder(dividingBy: 4) * 0.04),
                            y: 0.30 + (offset >= 4 ? 0.10 : 0), width: 0.25, height: 0.25))
        selected = areas.count - 1
    }

    mutating func select(_ index: Int) {
        guard !isDragging, areas.indices.contains(index) else { return }
        selected = index
    }

    mutating func removeSelected() {
        guard !isDragging, let selected, areas.indices.contains(selected) else { return }
        areas.remove(at: selected)
        self.selected = areas.isEmpty ? nil : min(selected, areas.count - 1)
    }

    mutating func clear() {
        guard !isDragging else { return }
        areas.removeAll()
        selected = nil
    }

    func value(for edge: Edge) -> Double {
        guard let selected, areas.indices.contains(selected) else { return 0 }
        let r = areas[selected]
        switch edge {
        case .left: return r.minX
        case .top: return r.minY
        case .right: return r.maxX
        case .bottom: return r.maxY
        }
    }

    mutating func set(_ edge: Edge, to value: Double) {
        guard !isDragging, value.isFinite, let selected, areas.indices.contains(selected) else { return }
        let r = areas[selected]
        var x = r.minX, y = r.minY, right = r.maxX, bottom = r.maxY
        switch edge {
        case .left: x = min(right - Self.minimum, max(0, value))
        case .top: y = min(bottom - Self.minimum, max(0, value))
        case .right: right = max(x + Self.minimum, min(1, value))
        case .bottom: bottom = max(y + Self.minimum, min(1, value))
        }
        areas[selected] = CGRect(x: x, y: y, width: right - x, height: bottom - y)
    }

    var isReady: Bool {
        !isDragging && (1...Self.limit).contains(areas.count) && areas.allSatisfy {
            $0.minX.isFinite && $0.minY.isFinite && $0.maxX.isFinite && $0.maxY.isFinite &&
                $0.minX >= 0 && $0.minY >= 0 && $0.maxX <= 1 && $0.maxY <= 1 &&
                $0.width >= Self.minimum - 0.0000001 && $0.height >= Self.minimum - 0.0000001
        }
    }

    // The engine accepts [blur, [[left, top, right, bottom], ...]].
    func option() throws -> String {
        guard isReady else { throw QError("Add at least one valid cover area.") }
        struct Payload: Encodable {
            let blur: Bool
            let areas: [[Double]]
            func encode(to encoder: Encoder) throws {
                var out = encoder.unkeyedContainer()
                try out.encode(blur)
                try out.encode(areas)
            }
        }
        let data = try JSONEncoder().encode(Payload(blur: blur, areas: areas.map {
            [$0.minX, $0.minY, $0.maxX, $0.maxY]
        }))
        return String(decoding: data, as: UTF8.self)
    }
}

private struct VideoCoverShape: Shape {
    let areas: [CGRect]
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for r in areas {
            path.addRect(CGRect(x: r.minX * rect.width, y: r.minY * rect.height,
                                width: r.width * rect.width, height: r.height * rect.height))
        }
        return path
    }
}

/// A still preview provides an accurate coordinate surface even for formats
/// that AVPlayer cannot decode. The export applies these areas for the full clip.
struct VideoCoverEditor: View {
    @Binding var cover: VideoCover
    let request: MediaJob.Preview?
    let hdr: Bool

    @State private var rendered: (request: MediaJob.Preview, image: CGImage)?
    @State private var failed = false
    @State private var tracking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { proxy in
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                    if let request, let rendered, rendered.request == request {
                        let size = Self.fit(CGSize(width: rendered.image.width, height: rendered.image.height),
                                            inside: proxy.size)
                        surface(rendered.image, size: size)
                            .frame(width: size.width, height: size.height)
                    } else if failed {
                        Text("Couldn’t load the video preview.")
                            .foregroundStyle(.secondary).font(.callout)
                    } else if request != nil {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Enter a valid frame time to preview.")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
            .frame(height: 300)
            HStack {
                Button("Add area") { cover.add() }.disabled(cover.areas.count >= VideoCover.limit || cover.isDragging)
                Button("Remove area") { cover.removeSelected() }.disabled(cover.selected == nil || cover.isDragging)
                Button("Clear areas") { cover.clear() }.disabled(cover.areas.isEmpty || cover.isDragging)
                Spacer(minLength: 0)
                Text("\(cover.areas.count) of 8 areas").font(.caption).foregroundStyle(.secondary)
            }
            if !cover.areas.isEmpty {
                Picker("Area", selection: Binding(get: { cover.selected ?? 0 }, set: { cover.select($0) })) {
                    ForEach(cover.areas.indices, id: \.self) { index in
                        Text("Area \(index + 1)").tag(index)
                    }
                }
                .disabled(cover.isDragging)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading) {
                    ForEach(VideoCover.Edge.allCases, id: \.self) { edge in
                        HStack {
                            Text(edge.title)
                            Spacer(minLength: 4)
                            TextField(edge.title, value: Binding(get: { cover.value(for: edge) },
                                                               set: { cover.set(edge, to: $0) }),
                                      format: .percent.precision(.fractionLength(1)))
                                .labelsHidden().multilineTextAlignment(.trailing)
                                .monospacedDigit().frame(width: 72)
                        }
                    }
                }
                .disabled(cover.isDragging)
            }
            Toggle("Blur instead of black", isOn: $cover.blur)
            Text("Drag to add an area, drag inside to move it, or use its lower-right handle to resize it.")
                .font(.callout).foregroundStyle(.secondary)
            Text("Areas apply throughout the video. Check the entire saved video before sharing.")
                .font(.callout).foregroundStyle(.secondary)
            if cover.blur {
                Label("Blur can leave text readable. Use black for sensitive information.",
                      systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
        }
        .task(id: request) {
            failed = false
            guard let request else { rendered = nil; return }
            do {
                try await Task.sleep(for: .milliseconds(150))
                let image = try await request.displayImage(hdr: hdr)
                try Task.checkCancellation()
                rendered = image.map { (request, $0) }
                failed = image == nil
            } catch {
                if !Task.isCancelled { rendered = nil; failed = true }
            }
        }
        .onDisappear {
            if tracking { cover.end(); tracking = false }
        }
    }

    static func fit(_ image: CGSize, inside box: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0, box.width > 0, box.height > 0 else { return .zero }
        let scale = min(box.width / image.width, box.height / image.height)
        return CGSize(width: image.width * scale, height: image.height * scale)
    }

    private func surface(_ image: CGImage, size: CGSize) -> some View {
        ZStack {
            Image(decorative: image, scale: 1).resizable()
            if cover.blur {
                Image(decorative: image, scale: 1).resizable().blur(radius: 9)
                    .mask(VideoCoverShape(areas: cover.areas))
            } else {
                VideoCoverShape(areas: cover.areas).fill(.black)
            }
            ForEach(cover.areas.indices, id: \.self) { index in
                let area = cover.areas[index]
                let frame = CGRect(x: area.minX * size.width, y: area.minY * size.height,
                                   width: area.width * size.width, height: area.height * size.height)
                let color = cover.selected == index ? Color.yellow : Color.cyan
                Rectangle().strokeBorder(color, lineWidth: 1.5)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
                Circle().fill(color).frame(width: 9, height: 9)
                    .position(x: frame.maxX, y: frame.maxY)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { event in
                if !tracking {
                    tracking = true
                    cover.begin(at: event.startLocation, in: size)
                }
                cover.change(to: event.location, in: size)
            }
            .onEnded { _ in
                cover.end()
                tracking = false
            })
        .accessibilityLabel("Video cover preview")
        .accessibilityHint("Use Add area and the edge fields to edit areas with the keyboard.")
    }
}
