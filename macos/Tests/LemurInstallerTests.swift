import Foundation
import Darwin

/// Offline checks. Set LEMURCAM_TEST_ARCHIVE to the official v1.8 zip to
/// exercise the real signature and extraction checks. Never installs or opens it.
@main
struct LemurInstallerTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw TestFailure(message: message) }
    }

    struct TestFailure: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    static func rejects(_ expected: LemurInstaller.Failure, _ body: () throws -> Void) throws {
        do { try body() }
        catch let failure as LemurInstaller.Failure {
            if failure == expected { return }
            throw TestFailure(message: "Unexpected failure: \(failure)")
        }
        throw TestFailure(message: "Expected rejection: \(expected)")
    }

    /// First-run wiring uses a throwaway Application Support tree. No real
    /// cameras, apps, permission prompts or user preferences are involved.
    static func testFirstSource(in root: URL) throws {
        let fm = FileManager.default
        let app = root.appendingPathComponent("fixture.app")
        let contents = app.appendingPathComponent("Contents")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = contents.appendingPathComponent("Info.plist")
        let relay = BridgeCameraRelay(port: 30001, token: String(repeating: "a", count: 48))
        func adapter(version: String, build: String) throws -> LemurFirstSource? {
            let info = ["CFBundleShortVersionString": version, "CFBundleVersion": build]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist)
            return LemurFirstSource(verifiedApp: app, endpoint: relay, support: root)
        }
        let unknown = try adapter(version: "1.9", build: "11")
        let changed = try adapter(version: "1.8", build: "12")
        try check(unknown == nil && changed == nil, "Unknown LemurCam versions require manual setup.")
        guard let first = try adapter(version: "1.8", build: "11") else {
            throw TestFailure(message: "Expected the tested LemurCam version.")
        }
        let dir = root.appendingPathComponent("LemurCam")
        let list = dir.appendingPathComponent("sources.json")
        try check(first.status() == .missing && !fm.fileExists(atPath: dir.path), "Inspection must have no side effects.")
        try first.create()
        let bytes = try Data(contentsOf: list)
        var attrs = stat()
        try check(lstat(list.path, &attrs) == 0 && attrs.st_mode & 0o777 == 0o600, "The camera list must be private.")
        let rows = try JSONSerialization.jsonObject(with: bytes) as? [[String: Any]]
        let item = rows?.first
        let type = item?["sourceType"] as? [String: [String: [String: String]]]
        try check(first.status() == .saved && rows?.count == 1 && item?["name"] as? String == "QUANT" &&
                  type?["rtsp"]?["_0"]?["url"] == relay.url, "Unexpected LemurCam camera schema.")
        let other = BridgeCameraRelay(port: 30002, token: String(repeating: "b", count: 48))
        let renewed = LemurFirstSource(verifiedApp: app, endpoint: other, support: root)
        try check(renewed?.status() == .manual, "An old camera address must not be reported as current.")

        func expectNoWrite() throws {
            do { try first.create() } catch { return }
            throw TestFailure(message: "Unexpected replacement of a camera list.")
        }
        try expectNoWrite()
        let after = try Data(contentsOf: list)
        try check(after == bytes, "A second click must leave the same camera UUID.")
        for saved in ["[]", "broken", "[{\"name\":\"Existing\"}]", String(repeating: "x", count: 1025)] {
            let original = Data(saved.utf8)
            try original.write(to: list)
            try check(first.status() == .manual, "An existing camera list always takes precedence.")
            try expectNoWrite()
            let intact = try Data(contentsOf: list)
            try check(intact == original, "Existing data changed.")
        }
        try fm.removeItem(at: list)
        let target = root.appendingPathComponent("absent")
        try fm.createSymbolicLink(at: list, withDestinationURL: target)
        try check(first.status() == .manual, "Refuse a dangling camera-list symlink.")
        try expectNoWrite()
        try check(!fm.fileExists(atPath: target.path), "A symbolic link was followed.")
        try fm.removeItem(at: list)
        let remaining = try fm.contentsOfDirectory(atPath: dir.path)
        try check(remaining.isEmpty, "A temporary camera file was left behind.")
        try fm.removeItem(at: dir)
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: dir, withDestinationURL: target)
        try check(first.status() == .manual, "Refuse a redirected camera folder.")
        try expectNoWrite()
        let redirected = try fm.contentsOfDirectory(atPath: target.path)
        try check(redirected.isEmpty, "Wrote to a redirected camera folder.")
        print("First camera, schema, version gate, repeat setup, address change and no-overwrite checks passed.")
    }

    static func main() throws {
        try rejects(.integrity) { try LemurInstaller.verifyArchive(Data()) }
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("QUANT-Lemur-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }

        try testFirstSource(in: scratch)
        try LemurInstaller.checkLaunch(URL(fileURLWithPath: "/Applications/LemurCam.app"))
        for path in ["/private/var/folders/temporary/AppTranslocation/UUID/d/LemurCam.app",
                     "/Users/test/Applications/LemurCam.app", "/Applications/Other.app"] {
            try rejects(.location) { try LemurInstaller.checkLaunch(URL(fileURLWithPath: path)) }
        }
        try rejects(.location) { try LemurInstaller.checkLaunch(nil) }
        let missing = scratch.appendingPathComponent("missing.app")
        let missingResult = try LemurInstaller.inspectExisting(at: missing)
        try check(missingResult == nil, "A missing app must be absent.")
        let fake = scratch.appendingPathComponent("fake.app", isDirectory: true)
        try fm.createDirectory(at: fake, withIntermediateDirectories: false)
        try rejects(.conflict) { _ = try LemurInstaller.inspectExisting(at: fake) }
        let link = scratch.appendingPathComponent("link.app")
        try fm.createSymbolicLink(at: link, withDestinationURL: fake)
        try rejects(.conflict) { _ = try LemurInstaller.inspectExisting(at: link) }
        let dangling = scratch.appendingPathComponent("dangling.app")
        try fm.createSymbolicLink(at: dangling, withDestinationURL: missing)
        try rejects(.conflict) { _ = try LemurInstaller.inspectExisting(at: dangling) }
        let invalidArchive = scratch.appendingPathComponent("invalid.zip")
        try Data("untrusted".utf8).write(to: invalidArchive)
        try rejects(.integrity) { _ = try LemurInstaller.unpack(invalidArchive, in: scratch) }

        if let path = ProcessInfo.processInfo.environment["LEMURCAM_TEST_ARCHIVE"] {
            let archive = URL(fileURLWithPath: path)
            let bytes = try Data(contentsOf: archive)
            try LemurInstaller.verifyArchive(bytes)
            var damaged = bytes
            damaged[damaged.startIndex] ^= 1
            try rejects(.integrity) { try LemurInstaller.verifyArchive(damaged) }
            let app = try LemurInstaller.unpack(archive, in: scratch)
            try LemurInstaller.verifyApp(app)
            let existing = try LemurInstaller.inspectExisting(at: app)
            try check(existing == app, "A verified app must be recognized.")
            try LemurInstaller.markQuarantined(app)
            let quarantineLength = getxattr(app.path, "com.apple.quarantine", nil, 0, 0, 0)
            try check(quarantineLength > 0, "The app must retain download quarantine.")
            try LemurInstaller.verifyApp(app)
            let appLink = scratch.appendingPathComponent("real-link.app")
            try fm.createSymbolicLink(at: appLink, withDestinationURL: app)
            try rejects(.conflict) { _ = try LemurInstaller.inspectExisting(at: appLink) }
            let plist = app.appendingPathComponent("Contents/Info.plist")
            try Data("tampered".utf8).write(to: plist)
            try rejects(.signature) { try LemurInstaller.verifyApp(app) }
        } else {
            print("Official archive checks skipped; set LEMURCAM_TEST_ARCHIVE.")
        }
        print("Lemur installer offline checks passed.")
    }
}
