// Publish a verified build on the same volume. The build script owns the
// temporary directory and removes it on exit, even after an interruption.
import Darwin
import Foundation

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

private struct AppInfo: Decodable {
    let CFBundleIdentifier: String
}

private func isQuant(_ app: URL) -> Bool {
    var status = stat()
    guard lstat(app.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
          let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
          let info = try? PropertyListDecoder().decode(AppInfo.self, from: data) else { return false }
    return info.CFBundleIdentifier == "org.quant-community.mac.alpha"
}

guard CommandLine.arguments.count == 2 else { fail("Expected the temporary build directory.") }
let stage = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let source = stage.appendingPathComponent("QUANT.app", isDirectory: true)
let target = stage.deletingLastPathComponent().appendingPathComponent("QUANT.app", isDirectory: true)
guard stage.lastPathComponent.hasPrefix(".quant."), isQuant(source) else {
    fail("Missing or invalid staged QUANT.app.")
}

// A plain move can nest one bundle inside another when two builds finish
// together. On replacement, exchange both names in a single filesystem call
// so the previous app never needs to be moved aside or restored by a trap.
if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) != 0 {
    let error = errno
    guard error == EEXIST else { fail("Cannot publish QUANT.app. \(String(cString: strerror(error)))") }
    guard isQuant(target) else { fail("Refusing to replace unrelated item at \(target.path)") }
    if renamex_np(source.path, target.path, UInt32(RENAME_SWAP)) != 0 {
        let reason = String(cString: strerror(errno))
        fail("Cannot exchange QUANT.app. \(reason). Try a new output directory on a local volume.")
    }
}
