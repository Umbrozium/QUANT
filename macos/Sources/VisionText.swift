import Darwin
import Foundation
@preconcurrency import Vision

/// One language policy and cancellable recognition path for screen regions,
/// local images, scans and document tables.
enum QVisionText {
    // Vision may finish loading its model long after cancel() returns. Keep that
    // work serial and separate from the task owning the staging directory.
    private static let recognitionQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "QUANT.OCR"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    // On Apple silicon running x86_64 code, Vision can reject every
    // accurate request. Restrict this fallback to the translated process.
    static let translated: Bool = {
        #if arch(x86_64)
        var value: Int32 = 0
        var size = MemoryLayout.size(ofValue: value)
        return sysctlbyname("sysctl.proc_translated", &value, &size, nil, 0) == 0 && value == 1
        #else
        return false
        #endif
    }()

    static var translationHint: String {
        String(localized: "Rosetta limits text recognition to fewer languages. For better accuracy, run QUANT natively on Apple silicon.")
    }

    private static func makeRequest() -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = translated ? .fast : .accurate
        request.usesLanguageCorrection = true
        return request
    }

    static func languages() throws -> [String] {
        try makeRequest().supportedRecognitionLanguages()
    }

    static func read(_ image: CGImage, language: String = "",
                     layout: (@Sendable ([VNRecognizedTextObservation]) -> String)? = nil) async throws -> String {
        try Task.checkCancellation()
        let request = makeRequest()
        if language.isEmpty {
            request.automaticallyDetectsLanguage = true
        } else if let supported = QReaderLanguage.match(Locale.Language(identifier: language),
                                                        in: try request.supportedRecognitionLanguages()) {
            request.recognitionLanguages = [supported]
        } else if translated {
            throw QError(verbatim: translationHint)
        } else {
            request.automaticallyDetectsLanguage = true
        }
        // Once enqueued, only cancel() may access the request outside its operation.
        let result = AsyncThrowingStream<String, Error> { continuation in
            let operation = BlockOperation {
                do {
                    let text = try autoreleasepool {
                        try VNImageRequestHandler(cgImage: image).perform([request])
                        let observations = request.results ?? []
                        if let layout { return layout(observations) }
                        return observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
                    }
                    continuation.yield(text)
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { reason in
                if case .cancelled = reason {
                    operation.cancel()
                    request.cancel()
                }
            }
            Self.recognitionQueue.addOperation(operation)
        }
        var iterator = result.makeAsyncIterator()
        guard let text = try await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return text
    }
}

struct QReaderLanguage: Identifiable {
    let code: Locale.Language
    var id: String { code.minimalIdentifier }
    var name: String {
        Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en").localizedString(forIdentifier: id) ?? id
    }

    static func match(_ wanted: Locale.Language, in supported: [String]) -> String? {
        if let match = supported.first(where: { Locale.Language(identifier: $0).isEquivalent(to: wanted) }) {
            return match
        }
        // Translation offers more regional variants than Vision. Respect
        // script differences, e.g. Traditional versus Simplified Chinese.
        return supported.first {
            let candidate = Locale.Language(identifier: $0)
            return candidate.languageCode == wanted.languageCode && candidate.script == wanted.script
        }
    }
}
