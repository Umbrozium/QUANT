import SwiftUI

/// A deliberate request avoids opening the chosen folder (and a possible
/// macOS privacy prompt) just because someone looked at a recording tool.
struct CaptureRecovery: View {
    let kind: CaptureRecordingStage.Kind
    @State private var request: UUID?
    @State private var result: Result<[URL], Error>?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                result = nil
                request = UUID()
            } label: {
                Label("Check for interrupted recordings", systemImage: "clock.arrow.circlepath")
            }
            .disabled(request != nil && result == nil)
            switch result {
            case .success(let folders) where !folders.isEmpty:
                Label("Interrupted recording files were found. Some may be incomplete.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(MacInk.hint)
                Button("Review interrupted recordings in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(folders)
                }
            case .success:
                Text("No interrupted recordings found.").foregroundStyle(MacInk.hint)
            case .failure(let error):
                Text(error.localizedDescription).foregroundStyle(MacInk.warning).textSelection(.enabled)
            case nil:
                if request != nil { ProgressView("Checking…").controlSize(.small) }
            }
        }
        .task(id: request) {
            guard let request else { return }
            let folder = Q.outputDirectory
            let scan = Task.detached(priority: .utility) { [kind] in
                try CaptureRecordingStage.interrupted(in: folder, kind: kind)
            }
            let found = await withTaskCancellationHandler { await scan.result } onCancel: { scan.cancel() }
            guard !Task.isCancelled, self.request == request else { return }
            if folder == Q.outputDirectory { result = found }
            else { self.request = nil }
        }
    }
}
