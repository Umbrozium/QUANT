import SwiftUI

struct NetworkQualityView: View {
    @State private var test: Task<Void, Never>?
    @State private var started = Date()
    @State private var report: SystemNetworkReport?
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                HStack(alignment: .top, spacing: 12) {
                    metric("Download", report?.downloadMbps, "Mbps")
                    Divider()
                    metric("Upload", report?.uploadMbps, "Mbps")
                    Divider()
                    metric("Idle latency", report?.latencyMS, "ms")
                    Divider()
                    metric("Responsiveness", report?.responsiveness, "RPM")
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
            }

            Text("Apple’s networkQuality test uploads and downloads data simultaneously for up to 15 seconds. A sustained 100 Mbps in one direction uses about 188 MB in 15 seconds. Faster connections can use gigabytes of your data plan.")
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                if let test {
                    ProgressView().controlSize(.small)
                    TimelineView(.periodic(from: started, by: 1)) { context in
                        Text("Testing connection · \(max(0, Int(context.date.timeIntervalSince(started)))) s")
                            .monospacedDigit()
                    }
                    Spacer()
                    Button("Cancel") { test.cancel() }
                } else {
                    Button(QLanguage.label(report == nil ? "Start speed test" : "Test again"), action: start)
                        .buttonStyle(.borderedProminent)
                    if let report {
                        QCopyButton(text: report.summary, title: String(localized: "Copy results"))
                        Spacer()
                        if let name = report.interface {
                            Text("Interface \(name)").foregroundStyle(MacInk.hint)
                        }
                    }
                }
            }

            if !message.isEmpty { Text(message).textSelection(.enabled) }
            Text("Idle latency measures round-trip time without heavy traffic. Responsiveness counts round trips per minute (RPM) under load. Higher RPM is better.")
                .foregroundStyle(MacInk.hint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onDisappear { test?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            test?.cancel()
        }
    }

    private func metric(_ name: String, _ value: Double?, _ unit: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(QLanguage.label(name)).font(.callout).foregroundStyle(MacInk.hint)
            Text(SystemNetworkReport.format(value))
                .font(.title.weight(.semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(unit).font(.caption).foregroundStyle(MacInk.hint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func start() {
        guard test == nil else { return }
        report = nil
        message = ""
        started = Date()
        test = Task {
            defer { test = nil }
            do {
                let result = try await SystemNetworkReport.measure()
                try Task.checkCancellation()
                report = result
            } catch {
                message = Task.isCancelled ? String(localized: "Test cancelled.") : error.localizedDescription
            }
        }
    }
}
