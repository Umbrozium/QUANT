import Foundation
import CryptoKit
import Security
import Darwin

/// Installs the official LemurCam release only after an explicit user action.
enum LemurInstaller {
    static let release = URL(string: "https://github.com/steelbrain/LemurCam/releases/download/v1.8/LemurCam.zip")!
    static let digest = "b609d42402345a56747d3ec0af9efd51bd317118de0cf559c3229dad4a8074f8"
    static let maximumBytes = 32 * 1024 * 1024
    static let bundleID = "cam.lemur.app"
    static let extensionID = "cam.lemur.app.extension"
    static let teamID = "2KG9772KH6"
    private static let extensionPath = "Contents/Library/SystemExtensions/cam.lemur.app.extension.systemextension"
    private static let destination = URL(fileURLWithPath: "/Applications/LemurCam.app", isDirectory: true)

    enum Failure: LocalizedError {
        case download, integrity, extraction, signature, conflict, timeout, location, quarantine
        var errorDescription: String? {
            switch self {
            case .download: return String(localized: "The LemurCam download failed. Check your internet connection and try again.")
            case .integrity: return String(localized: "The LemurCam download did not match the official release.")
            case .extraction: return String(localized: "LemurCam could not be unpacked.")
            case .signature: return String(localized: "The LemurCam app or its camera extension could not be verified.")
            case .conflict: return String(localized: "A LemurCam installation already exists and could not be verified. Move it manually before installing.")
            case .timeout: return String(localized: "LemurCam was not installed. Try again and drag it to Applications in Finder.")
            case .location: return String(localized: "Quit LemurCam. In Finder, move LemurCam out of Applications and back in, then open it again.")
            case .quarantine: return String(localized: "The macOS download security information could not be saved.")
            }
        }
    }

    // LemurCam 1.8 requires /Applications to activate its camera extension.
    static func installed() async throws -> URL? {
        try inspectExisting(at: destination)
    }

    static func checkLaunch(_ url: URL?) throws {
        guard url?.standardizedFileURL.path == destination.path else { throw Failure.location }
    }

    static func inspectExisting(at url: URL) throws -> URL? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw Failure.conflict
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw Failure.conflict }
        do { try verifyApp(url) } catch { throw Failure.conflict }
        return url
    }

    /// Finder performs the final move. Directly copying a quarantined app into
    /// /Applications can still launch a read-only AppTranslocation copy.
    static func install(reveal: @MainActor @Sendable (URL) -> Void) async throws -> URL {
        if let app = try await installed() { return app }
        let bytes: Data
        do {
            bytes = try await LemurDownload.fetch(release, limit: maximumBytes)
        } catch {
            try Task.checkCancellation()
            throw Failure.download
        }
        try Task.checkCancellation()
        try verifyArchive(bytes)

        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("QUANT-LemurCam-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let app = scratch.appendingPathComponent("LemurCam.app", isDirectory: true)
        let shortcut = scratch.appendingPathComponent("Applications")
        let archive = scratch.appendingPathComponent("LemurCam.zip")
        var staged = stat()
        defer {
            // The folder is visible in Finder. Never recursively remove it or
            // erase a different item a user may have moved into it.
            var current = stat()
            if staged.st_ino != 0, lstat(app.path, &current) == 0,
               staged.st_dev == current.st_dev, staged.st_ino == current.st_ino {
                try? fm.removeItem(at: app)
            }
            if (try? fm.destinationOfSymbolicLink(atPath: shortcut.path)) == "/Applications" {
                _ = unlink(shortcut.path)
            }
            _ = unlink(scratch.appendingPathComponent(".DS_Store").path)
            _ = rmdir(scratch.path)
        }
        try bytes.write(to: archive, options: .withoutOverwriting)
        do {
            defer { try? fm.removeItem(at: archive) }
            _ = try unpack(archive, in: scratch)
        }
        guard lstat(app.path, &staged) == 0 else { throw Failure.extraction }
        try verifyApp(app)
        try markQuarantined(app)
        try fm.createSymbolicLink(atPath: shortcut.path, withDestinationPath: "/Applications")
        try Task.checkCancellation()
        if let existing = try await installed() { return existing }
        await reveal(app)
        // Allow Finder to finish a cross-volume copy before checking the
        // signature. Only open a fully verified app at the expected location.
        var incomplete = 0
        for _ in 0..<240 {
            try await Task.sleep(for: .milliseconds(750))
            do {
                if let installed = try await installed() { return installed }
                incomplete = 0
            } catch {
                incomplete += 1
                if incomplete >= 6 { throw error }
            }
        }
        throw Failure.timeout
    }

    static func verifyArchive(_ bytes: Data) throws {
        guard bytes.count <= maximumBytes,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest
        else { throw Failure.integrity }
    }

    // The pinned archive is checked before invoking ditto. The caller supplies
    // a newly created private directory.
    static func unpack(_ archive: URL, in directory: URL) throws -> URL {
        var info = stat()
        guard lstat(archive.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, info.st_size <= maximumBytes,
              let bytes = try? Data(contentsOf: archive) else { throw Failure.integrity }
        try verifyArchive(bytes)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, directory.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw Failure.extraction }
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw Failure.extraction }
        return directory.appendingPathComponent("LemurCam.app", isDirectory: true)
    }

    static func verifyApp(_ app: URL) throws {
        try verifyCode(app, identifier: bundleID)
        try verifyCode(app.appendingPathComponent(extensionPath, isDirectory: true), identifier: extensionID)
    }

    private static func verifyCode(_ url: URL, identifier: String) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw Failure.signature }
        let requirementText = "anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\" and identifier \"\(identifier)\""
        var requirement: SecRequirement?
        var code: SecStaticCode?
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let requirement, let code else { throw Failure.signature }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { throw Failure.signature }
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = object as? [String: Any], dict["CFBundleIdentifier"] as? String == identifier
        else { throw Failure.signature }
    }

    static func markQuarantined(_ app: URL) throws {
        let stamp = String(UInt64(Date().timeIntervalSince1970), radix: 16)
        let value = "0083;\(stamp);QUANT;\(UUID().uuidString)"
        let result = value.withCString { ptr in
            setxattr(app.path, "com.apple.quarantine", ptr, strlen(ptr), 0, 0)
        }
        guard result == 0 else { throw Failure.quarantine }
    }
}

/// A serial URLSession delegate limits bytes as they arrive, including when
/// Content-Length is missing or inaccurate.
private final class LemurDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private var bytes = Data()
    private var failure: Error?
    private var continuation: CheckedContinuation<Data, Error>?
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    private init(limit: Int) { self.limit = limit }

    static func fetch(_ url: URL, limit: Int) async throws -> Data {
        let download = LemurDownload(limit: limit)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                download.start(url, continuation: continuation)
            }
        } onCancel: {
            download.cancel()
        }
    }

    private func start(_ url: URL, continuation: CheckedContinuation<Data, Error>) {
        self.continuation = continuation
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForResource = 180
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: url)
        lock.lock()
        self.task = task
        let cancelled = self.cancelled
        lock.unlock()
        task.resume()
        if cancelled { task.cancel() }
    }

    private func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme?.lowercased() == "https",
              response.expectedContentLength <= Int64(limit) else {
            failure = LemurInstaller.Failure.download
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        guard data.count <= limit - bytes.count else {
            failure = LemurInstaller.Failure.download
            dataTask.cancel()
            return
        }
        bytes.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        self.task = nil
        lock.unlock()
        if let failure { continuation?.resume(throwing: failure) }
        else if let error { continuation?.resume(throwing: error) }
        else { continuation?.resume(returning: bytes) }
        continuation = nil
        session.finishTasksAndInvalidate()
    }
}
