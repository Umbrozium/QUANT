import Foundation

/// Swift passes arguments separately and reads only the helper's JSON result.
/// The output directory is chosen by the caller. The engine selects a category
/// inside it. The app never opens a path from stderr or a third-party tool.
enum QEngine {
    static func export(_ id: String, source: URL, option: String, in folder: URL) async throws -> [URL] {
        let reply = try await Q.run("quant-mac-engine", ["--json", id, source.path, option, folder.path])
        return try files(reply, in: folder, count: id == "voicesplit" ? (option == "3" ? 3 : 2) : 1)
    }

    static func files(_ reply: String, in folder: URL, count: Int) throws -> [URL] {
        let error = QError("The export did not create a readable file.")
        guard count > 0, let paths = try? JSONDecoder().decode([String].self, from: Data(reply.utf8)),
              paths.count == count else { throw error }
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        var seen = Set<URL>()
        return try paths.map { path in
            guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw error }
            let file = URL(fileURLWithPath: path, isDirectory: false)
            let parent = file.deletingLastPathComponent()
            guard parent.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == root.path,
                  (try? parent.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  info.isRegularFile == true, info.isSymbolicLink == false, (info.fileSize ?? 0) > 0,
                  seen.insert(file.resolvingSymlinksInPath().standardizedFileURL).inserted else { throw error }
            return file
        }
    }
}
