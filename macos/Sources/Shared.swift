import Darwin
import Foundation

/// One inventory for Settings and the command-line package check. Resolve
/// paths on demand so installing a tool while QUANT is open takes effect.
struct AppHelper: Identifiable {
    let id: String
    let title: String
    var required: Bool { Self.isPrivate(id) }
    static func isPrivate(_ name: String) -> Bool { name.hasPrefix("quant-mac-") }

    static let all: [AppHelper] = [
        .init(id: "quant-mac-engine", title: String(localized: "QUANT media engine")),
        .init(id: "quant-mac-pdf", title: String(localized: "QUANT PDF export")),
        .init(id: "ffmpeg", title: "FFmpeg"),
        .init(id: "ffprobe", title: "FFprobe"),
        .init(id: "yt-dlp", title: String(localized: "Online media")),
        .init(id: "node", title: String(localized: "Node.js for phone pairing")),
        .init(id: "soffice", title: String(localized: "LibreOffice for Office files"))
    ]
}

enum Q {
    static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    static let release = "Beta 1" + (build.map { " · Build \($0)" } ?? "")
    static let base = "QUANT" + ((Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        .map { " \($0)" } ?? "")

    static var outputDirectory: URL {
        if let location = UserDefaults.standard.string(forKey: "outputDirectory"), location.hasPrefix("/") {
            return URL(fileURLWithPath: location, isDirectory: true)
        }
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        return (movies ?? FileManager.default.homeDirectoryForCurrentUser)
            .appendingPathComponent("QUANT", isDirectory: true)
    }

    /// The UUID also keeps simultaneous exports and jobs with identical names separate.
    static func uniqueOutput(_ stem: String, ext: String) throws -> URL {
        try uniqueOutput(stem, ext: ext, in: outputDirectory)
    }

    static func uniqueOutput(_ stem: String, ext: String, in directory: URL) throws -> URL {
        guard directory.isFileURL else { throw QError("Choose a local output folder.") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let clean = stem.components(separatedBy: CharacterSet(charactersIn: "/:\0").union(.controlCharacters))
            .joined(separator: "-").trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        var prefix = String(clean.prefix(120))
        while prefix.utf8.count > 160 { prefix.removeLast() }
        var result = directory.appendingPathComponent((prefix.isEmpty ? "QUANT" : prefix)
                                                       + "-" + UUID().uuidString.prefix(8).lowercased())
        if !ext.isEmpty {
            guard ext.utf8.count < 48, !ext.contains("/"), !ext.contains(":"), !ext.contains("\0") else {
                throw QError("Choose a valid file extension.")
            }
            result.appendPathExtension(ext)
        }
        return result
    }

    static var toolDirectory: URL? { Bundle.main.resourceURL?.appendingPathComponent("tools", isDirectory: true) }
    // Keep host precedence in sync with src/engine/mac_tools.rs so that
    // Settings, previews and exports use the same local codecs.
    static let folders = [
        "/opt/homebrew/opt/ffmpeg-full/bin", "/opt/homebrew/bin",
        "/usr/local/opt/ffmpeg-full/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"
    ]
    static var hasStemModels: Bool {
        guard let tools = toolDirectory else { return false }
        let model = "sherpa-onnx-spleeter-2stems-int8/"
        return ["libonnxruntime.dylib", model + "vocals.int8.onnx", model + "accompaniment.int8.onnx"]
            .allSatisfy { FileManager.default.isReadableFile(atPath: tools.appendingPathComponent($0).path) }
    }
    static func executable(_ name: String) -> URL? {
        let fm = FileManager.default
        func canLaunch(_ path: String) -> Bool {
            // Directory search permission also passes isExecutableFile.
            // Follow normal installation symlinks to a regular file.
            var info = stat()
            return fm.isExecutableFile(atPath: path) && stat(path, &info) == 0 &&
                (info.st_mode & S_IFMT) == S_IFREG
        }
        if name.hasPrefix("/") {
            return canLaunch(name) ? URL(fileURLWithPath: name) : nil
        }
        guard !name.contains("/"), !name.isEmpty else { return nil }
        if let tools = toolDirectory {
            let item = tools.appendingPathComponent(name)
            let needs27 = ["ffmpeg", "ffprobe"].contains(name)
                && fm.fileExists(atPath: tools.appendingPathComponent("ffmpeg.macos27").path)
            if (!needs27 || ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27)
                && canLaunch(item.path) { return item }
        }
        // Bundled helpers share a private protocol with the Swift app. A
        // different copy on the host may speak an older protocol.
        guard !AppHelper.isPrivate(name) else { return nil }
        var paths = folders.map { $0 + "/" + name }
        if name == "soffice" { paths.insert("/Applications/LibreOffice.app/Contents/MacOS/soffice", at: 0) }
        return paths.first(where: canLaunch).map { URL(fileURLWithPath: $0) }
    }

    private static let jobs = CommandPool()
    @MainActor static func prepareForQuit() async {
        async let commands: Void = jobs.shutdown()
        await QFileJobs.shutdown()
        await commands
    }

    static func run(_ name: String, _ arguments: [String]) async throws -> String {
        try await run(name, arguments, input: nil)
    }

    static func run(_ name: String, _ arguments: [String], input: Data?) async throws -> String {
        try await text(bytes(name, arguments, input: input))
    }

    private static func text(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func bytes(_ name: String, _ arguments: [String], input: Data? = nil) async throws -> Data {
        let job = CommandJob()
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do { continuation.resume(returning: try run(job, name, arguments, input: input)) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        }, onCancel: { job.cancel() })
    }

    // Pairing already runs on serial network queues. Produce its ticket
    // there, in order, without blocking the main actor or a Swift executor.
    static func engineRequestOnWorker(_ arguments: [String], input: Data) throws -> String {
        try text(run(CommandJob(), "quant-mac-engine", arguments, input: input))
    }

    private static func run(_ job: CommandJob, _ name: String, _ arguments: [String], input: Data?) throws -> Data {
        guard let executableURL = executable(name) else {
            throw QError("Could not find \(name). Check the tools in Settings.")
        }
        try jobs.register(job)
        defer { jobs.finished(job) }
        return try job.execute(executableURL, arguments, input: input)
    }
}

/// A helper can exit before the Swift task removes its staging directory.
/// Keep the outer jobs alive through their own cleanup, including jobs that
/// never launch a process (PDFKit, Image I/O, file copies and moves).
@MainActor enum QFileJobs {
    private static var running: [UUID: Task<Void, Never>] = [:]
    private static var quitting = false

    static func start(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard !quitting else { return nil }
        let id = UUID()
        let task = Task(priority: .userInitiated) {
            defer { running[id] = nil }
            await operation()
        }
        running[id] = task
        return task
    }

    static func shutdown() async {
        quitting = true
        for task in running.values { task.cancel() }
        // A stalled external volume must not hold up a shutdown indefinitely.
        let deadline = ContinuousClock.now + .seconds(4)
        while !running.isEmpty && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { break }
        }
    }
}

/// Keep every command alive through shutdown so its temporary folder is removed.
private final class CommandPool: @unchecked Sendable {
    private let lock = NSLock()
    private var running: [ObjectIdentifier: CommandJob] = [:]
    private var quitting = false

    func register(_ job: CommandJob) throws {
        try lock.withLock {
            guard !quitting else { throw CancellationError() }
            running[ObjectIdentifier(job)] = job
        }
    }

    func finished(_ job: CommandJob) {
        lock.withLock { running[ObjectIdentifier(job)] = nil }
    }

    func shutdown() async {
        let outstanding = lock.withLock {
            quitting = true
            return Array(running.values)
        }
        outstanding.forEach { $0.cancel() }
        let start = ContinuousClock.now
        while !lock.withLock({ running.isEmpty }) {
            if ContinuousClock.now - start > .seconds(4) { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }
}

/// Foundation normally launches a command in its own process group. Only
/// address a group we observed at launch. A launcher may exit on TERM
/// while a child still holds the pipe or is writing an unfinished file.
struct QLaunchedProcess: Sendable {
    private let process: Process
    private let pid: pid_t
    private let ownsGroup: Bool

    init(_ process: Process) {
        self.process = process
        pid = process.processIdentifier
        ownsGroup = pid > 1 && pid != getpgrp() && getpgid(pid) == pid
    }

    func signal(_ value: Int32) {
        guard pid > 1 else { return }
        guard ownsGroup else {
            if process.isRunning { _ = Darwin.kill(pid, value) }
            return
        }
        let group = getpgid(pid)
        // Do not signal a different group, a replacement process at the
        // leader PID, or the app's own group. ESRCH also covers a reaped leader.
        guard (group == pid && process.isRunning) || (group == -1 && errno == ESRCH),
              pid != getpgrp() else { return }
        _ = Darwin.kill(-pid, value)
    }
}

/// File-backed streams avoid blocking a converter that writes verbose diagnostics to stderr.
private final class CommandJob: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let process = Process()
    private var child: QLaunchedProcess?

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return }
        cancelled = true
        guard let child else { return }
        child.signal(SIGTERM)
        // Allow our Rust helper to reap its children and clean partial exports.
        // A command that ignores SIGTERM must not linger after QUANT exits.
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                self.child?.signal(SIGKILL)
            }
        }
    }
    func execute(_ executable: URL, _ args: [String], input: Data?) throws -> Data {
        let fm = FileManager.default
        let scratch = try QOwnerAccess.makeScratch()
        defer { try? fm.removeItem(at: scratch) }
        func stream(_ name: String) throws -> FileHandle {
            let file = scratch.appendingPathComponent(name)
            guard fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw QError("Could not create a temporary file.")
            }
            let handle = try FileHandle(forUpdating: file)
            // Keep only the descriptor. A crash must not leave named logs.
            try fm.removeItem(at: file)
            return handle
        }
        // Bundled helpers consume stdin before replying. PDF selections can
        // exceed one pipe buffer. The Rust helper limits requests to 8 KiB.
        if let input, input.count > 8192, executable.lastPathComponent == "quant-mac-engine" {
            throw POSIXError(.E2BIG)
        }
        let response = input == nil ? nil : Pipe()
        let output = response == nil ? try stream("out") : nil
        let errors = try stream("err")
        defer { try? output?.close(); try? errors.close() }
        process.executableURL = executable
        process.arguments = args
        if let response { process.standardOutput = response }
        else { process.standardOutput = output }
        process.standardError = errors
        let pipe = input.map { _ in Pipe() }
        if let pipe {
            // A cancelled or failed process may close its end before the write.
            guard fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw POSIXError(.EIO)
            }
            process.standardInput = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        // A terminal launch can include credentials, debugger settings or
        // FFmpeg logging switches. Helpers only need a predictable local
        // environment and a private temporary directory for this command.
        process.environment = [
            "PATH": Q.folders.joined(separator: ":"),
            "HOME": ProcessInfo.processInfo.environment["HOME"] ?? fm.homeDirectoryForCurrentUser.path,
            "TMPDIR": scratch.path + "/", "LANG": "en_US.UTF-8",
            "ORT_DISABLE_TELEMETRY": "1"
        ]
        lock.lock()
        if cancelled { lock.unlock(); throw CancellationError() }
        do { try process.run() } catch { lock.unlock(); throw error }
        child = QLaunchedProcess(process)
        lock.unlock()
        var inputError: Error?
        if let input, let writer = pipe?.fileHandleForWriting {
            do { try writer.write(contentsOf: input) } catch { inputError = error }
            try? writer.close()
        }
        let reply = response?.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        lock.lock()
        let interrupted = cancelled
        if interrupted { child?.signal(SIGKILL) }
        child = nil
        lock.unlock()
        if interrupted { throw CancellationError() }
        guard process.terminationStatus == 0 else {
            let length = try errors.seekToEnd()
            try errors.seek(toOffset: length > 2500 ? length - 2500 : 0)
            let text = String(decoding: try errors.readToEnd() ?? Data(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw text.isEmpty ? QError("\(executable.lastPathComponent) stopped (\(process.terminationStatus)).") : QError(verbatim: text)
        }
        if let inputError { throw inputError }
        if let output {
            try output.seek(toOffset: 0)
            return try output.read(upToCount: 16_777_216) ?? Data()
        }
        return reply ?? Data()
    }
}
