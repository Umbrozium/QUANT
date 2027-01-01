import Foundation

// MARK: - One explicitly initiated transfer

enum QLimitedDownload {
    // The delegate may finish quitting before the cancelled task gets its next
    // turn. Register files synchronously and serialize cleanup with creation.
    final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var active = Set<URL>()
        private var terminating = false

        func prepare(_ data: Data, in parent: URL) throws -> URL {
            try lock.withLock {
                guard !terminating else { throw CancellationError() }
                let fm = FileManager.default
                let folder = try QOwnerAccess.makeScratch(in: parent)
                let config = folder.appendingPathComponent("request")
                active.insert(config)
                guard fm.createFile(atPath: config.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                    removeLocked(config)
                    throw QError("Could not prepare the download.")
                }
                return config
            }
        }

        func withLink(_ config: URL, transfer: () async throws -> String) async throws -> String {
            try await withTaskCancellationHandler {
                defer { clearLink(config) }
                try Task.checkCancellation()
                return try await transfer()
            } onCancel: {
                self.clearLink(config)
            }
        }

        func clearLink(_ config: URL) {
            lock.withLock {
                if active.contains(config) { try? FileManager.default.removeItem(at: config) }
            }
        }

        func finish(_ config: URL) { lock.withLock { removeLocked(config) } }

        func terminate() {
            lock.withLock {
                terminating = true
                for config in active { removeLocked(config) }
            }
        }

        private func removeLocked(_ config: URL) {
            guard active.contains(config) else { return }
            let fm = FileManager.default
            try? fm.removeItem(at: config)
            // Keep a failed cleanup registered for another attempt on quit.
            if (try? fm.removeItem(at: config.deletingLastPathComponent())) != nil {
                active.remove(config)
            }
        }
    }

    static let requests = Requests()
    static func cleanupForTermination() { requests.terminate() }

    enum Unit: String, CaseIterable {
        case bits = "Mbps", bytes = "MB/s"
        var multiplier: Double { self == .bits ? 125_000 : 1_000_000 }
        var range: String { self == .bits ? String(localized: "0.1 to 10000 Mbps") : String(localized: "0.0125 to 1250 MB/s") }
    }

    struct Sample {
        let bytes: Int64
        let elapsed: TimeInterval
        let unit: Unit

        var average: Double { elapsed > 0 ? Double(bytes) / elapsed / unit.multiplier : 0 }

        var detail: String {
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            guard bytes > 0, elapsed > 0 else { return size }
            let rate = average.formatted(.number.precision(.significantDigits(1...4)))
            return String(localized: "\(size) received · \(rate) \(unit.rawValue) average")
        }
    }

    private static let allowedRates = TrafficBudget.rates

    static func rate(_ text: String, unit: Unit) -> Int? {
        let number = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        guard number.utf8.count <= 24, number.allSatisfy({ "0123456789.".contains($0) }),
              let value = Double(number), (Double(allowedRates.lowerBound)...Double(allowedRates.upperBound)).contains(value * unit.multiplier)
        else { return nil }
        return Int((value * unit.multiplier).rounded())
    }

    static func address(_ text: String) -> URL? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._:[]"))
        guard raw.utf8.count <= 16_384,
              var parts = URLComponents(string: raw, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.encodedHost, !host.isEmpty, !host.hasPrefix("."), !host.contains(".."),
              host.rangeOfCharacter(from: hostCharacters.inverted) == nil,
              parts.user == nil, parts.password == nil,
              parts.rangeOfPort == nil || (1...65535).contains(parts.port ?? 0)
        else { return nil }
        parts.fragment = nil
        // The URL is the only value inserted into a quoted curl configuration line.
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\"\\"))
        guard let url = parts.url, url.absoluteString.rangeOfCharacter(from: forbidden) == nil
        else { return nil }
        return url
    }

    static func configuration(for url: URL) throws -> Data {
        guard let valid = address(url.absoluteString) else { throw QError("Check the direct file link.") }
        return Data("url = \"\(valid.absoluteString)\"\n".utf8)
    }

    static func filename(_ url: URL) -> (stem: String, ext: String) {
        let name = url.hasDirectoryPath ? "" : url.deletingPathExtension().lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_. "))
        let stem = name.components(separatedBy: allowed.inverted).joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". -"))
        let ext = url.hasDirectoryPath ? "" : url.pathExtension
        let safe = (1...16).contains(ext.count) && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return (stem.isEmpty ? "Download" : stem, safe ? ext : "bin")
    }

    static func arguments(_ url: URL, rate: Int, config: URL, partial: URL) -> [String] {
        let redirects = url.scheme?.lowercased() == "https" ? "=https" : "=http,https"
        return [
            "--disable", "--globoff", "--silent", "--show-error", "--fail",
            "--proto", "=http,https", "--proto-redir", redirects, "--disallow-username-in-url",
            "--location", "--max-redirs", "5", "--connect-timeout", "20",
            "--speed-limit", "1", "--speed-time", "45", "--limit-rate", String(rate),
            "--output", partial.path, "--write-out", "%{http_code}", "--config", config.path
        ]
    }

    static func fetch(_ url: URL, rate: Int, temporaryDirectory: URL = QOwnerAccess.temporaryRoot,
                      outputDirectory: URL? = nil, transfer: (String, [String]) async throws -> String = Q.run,
                      progress: @escaping @MainActor @Sendable (Int64) -> Void) async throws -> URL {
        try Task.checkCancellation()
        guard allowedRates.contains(rate) else { throw QError("Choose a download speed within the supported range.") }
        let data = try configuration(for: url)
        let name = filename(url)
        let fm = FileManager.default
        // Keep signed links out of process arguments, recent items and the output folder.
        let config = try requests.prepare(data, in: temporaryDirectory)
        defer { requests.finish(config) }
        let partial = config.deletingLastPathComponent().appendingPathComponent("download.part")
        let watchedFile = partial.path
        let monitor = Task {
            let fm = FileManager()
            var linkNeeded = true
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(500))
                if let size = try? fm.attributesOfItem(atPath: watchedFile)[.size] as? NSNumber {
                    // curl has already parsed the request once it creates the output.
                    if linkNeeded { requests.clearLink(config); linkNeeded = false }
                    let bytes = size.int64Value
                    await MainActor.run {
                        if !Task.isCancelled { progress(bytes) }
                    }
                }
            }
        }
        defer { monitor.cancel() }
        let args = arguments(url, rate: rate, config: config, partial: partial)
        let status = try await requests.withLink(config) {
            try await transfer("/usr/bin/curl", args)
        }
        monitor.cancel()
        try Task.checkCancellation()
        guard let code = Int(status) else {
            throw QError("The server did not return a file. Check the direct link.")
        }
        // A successful HTTP exchange can still mean queued work, no content or
        // a byte range. This direct GET never requests a range or resumes a file.
        guard code == 200 || code == 203 else {
            throw QError("HTTP \(code) did not return a complete file. Check the direct link.")
        }

        // Preserve macOS download handling. Never launch received content automatically.
        try Q.markWebDownload(partial)
        let finalSize = try fm.attributesOfItem(atPath: partial.path)[.size] as? NSNumber
        try Task.checkCancellation()
        let output = try Q.uniqueOutput(name.stem, ext: name.ext, in: outputDirectory ?? Q.outputDirectory)
        try Task.checkCancellation()
        try fm.moveItem(at: partial, to: output)
        // A short transfer may complete before the first timer tick.
        if let finalSize { await progress(finalSize.int64Value) }
        return output
    }
}
