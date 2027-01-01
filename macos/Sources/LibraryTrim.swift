import SwiftUI

struct LibraryTrim: View {
    let source: URL
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var clip: MediaCut?
    @State private var start = ""
    @State private var end = ""
    @State private var copy = false
    @State private var result: URL?
    @State private var failure: String?
    @State private var export: Task<Void, Never>?
    @State private var stopping = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Trim video", systemImage: "scissors").font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            HStack {
                Text(source.lastPathComponent).lineLimit(1).truncationMode(.middle).help(source.path)
                Spacer()
                if let clip, result == nil {
                    Button("Reset times") {
                        start = MediaCut.time(0, locale: locale)
                        end = MediaCut.time(clip.duration, locale: locale)
                    }
                    .disabled(export != nil || clip.range(from: start, to: end) == 0..<clip.duration)
                }
            }
            if let clip {
                editor(clip).disabled(export != nil || result != nil)
            } else if failure == nil {
                ProgressView("Reading video…").controlSize(.small)
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(MacInk.warning).fixedSize(horizontal: false, vertical: true)
                    .lineLimit(3).help(failure)
            }
            if let result { ResultFile(url: result) }
            Divider()
            HStack {
                if let export {
                    ProgressView().controlSize(.small)
                    Text(stopping ? "Stopping…" : "Saving a copy…")
                    Spacer()
                    Button("Cancel") {
                        stopping = true
                        export.cancel()
                    }
                    .keyboardShortcut(.cancelAction).disabled(stopping)
                } else {
                    Spacer()
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    if let clip, result == nil {
                        let range = clip.range(from: start, to: end)
                        Button("Save trimmed copy") {
                            if let range { save(clip, range) }
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(range.flatMap { clip.lastPicture(in: $0) } == nil)
                    }
                }
            }
        }
        .padding(22).frame(width: 520, alignment: .leading)
        .interactiveDismissDisabled(export != nil)
        .onDisappear { export?.cancel() }
        .task {
            do {
                let item = try await MediaCut(source)
                start = MediaCut.time(0, locale: locale)
                end = MediaCut.time(item.duration, locale: locale)
                clip = item
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    private func editor(_ clip: MediaCut) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            let interval = clip.range(from: start, to: end)
            HStack(spacing: 18) {
                endpoint(String(localized: "Start time"), clip, $start, interval, last: false)
                endpoint(String(localized: "End time"), clip, $end, interval, last: true)
            }
            if let range = interval {
                GeometryReader { proxy in
                    let unit = proxy.size.width / CGFloat(clip.duration)
                    Capsule().fill(.quaternary)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(Color.accentColor)
                                .frame(width: max(1, unit * CGFloat(range.count)))
                                .offset(x: unit * CGFloat(range.lowerBound))
                        }
                        .clipShape(Capsule())
                }
                .frame(height: 5).accessibilityHidden(true)
                if clip.lastPicture(in: range) == nil {
                    Text("This part of the file has no video. Move the start or end time.")
                        .foregroundStyle(MacInk.warning).font(.callout).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Selection \(MediaCut.time(range.count, locale: locale)) of \(MediaCut.time(clip.duration, locale: locale))")
                        .monospacedDigit().foregroundStyle(MacInk.hint).font(.callout)
                }
            } else {
                Text("Enter times in seconds or minutes and seconds. Select at least 0.5 s within the video.")
                    .foregroundStyle(MacInk.warning).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if clip.canCopy {
                Toggle("Fast copy without re-encoding", isOn: $copy)
            }
            Group {
                if copy {
                    Label("Keeps video, audio and subtitles. Skips chapters and data tracks. Check for extra footage and metadata before sharing.",
                          systemImage: "exclamationmark.triangle").foregroundStyle(MacInk.warning)
                } else {
                    Text("Saves an 8-bit MP4 with the first video and audio tracks. Other tracks and subtitles are left out.")
                        .foregroundStyle(MacInk.hint)
                }
            }
            .font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func endpoint(_ label: String, _ clip: MediaCut, _ field: Binding<String>,
                          _ interval: Range<Int>?, last: Bool) -> some View {
        let value = MediaCut.milliseconds(field.wrappedValue)
        let bounds = clip.limits(last: last, opposite: last ? start : end)
        let fallback = last ? bounds.upperBound : bounds.lowerBound
        let time = min(bounds.upperBound, max(bounds.lowerBound, value ?? fallback))
        let preview = value == time ? clip.preview(interval ?? (last ? 0..<time : time..<clip.duration), last: last) : nil
        let slider = Binding<Double>(get: { Double(time) / 1000 }, set: {
            let ms = min(bounds.upperBound, max(bounds.lowerBound, Int(($0 * 1000).rounded())))
            field.wrappedValue = MediaCut.time(ms, locale: locale)
        })
        return VStack(alignment: .leading, spacing: 9) {
            MediaThumbnail(request: preview, hdr: clip.info.video?.hdr == true,
                           width: nil, height: 110)
            HStack {
                Text(label).fontWeight(.medium)
                Spacer(minLength: 4)
                TextField(label, text: field).labelsHidden().monospacedDigit().frame(width: 112)
                    .multilineTextAlignment(.trailing)
            }
            QStepSlider(label, value: slider,
                        in: (Double(bounds.lowerBound) / 1000)...(Double(bounds.upperBound) / 1000),
                        step: 0.01, unit: "s")
                .disabled(bounds.lowerBound == bounds.upperBound)
        }
    }

    private func save(_ clip: MediaCut, _ range: Range<Int>) {
        guard export == nil else { return }
        failure = nil
        let destination = Q.outputDirectory
        export = Task {
            defer {
                stopping = false
                export = nil
            }
            do {
                result = try await clip.export(range, copy: copy, to: destination)
                saved()
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}
