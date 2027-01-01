import CryptoKit
import Darwin
import Foundation

/// Only local builds opting into the bundled test package have an installer.
/// macOS owns authorization and installation. QUANT never runs a privileged
/// script, changes default devices, restarts coreaudiod or removes a driver.
struct MicInstaller {
    enum Status { case manual, offered, installed, conflict }
    static let driver = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/QUANTMicrophone.driver")
    private let destination: URL
    private let package: URL?
    private let digest: String?

    init(driver: URL = Self.driver, resources: URL? = Bundle.main.resourceURL,
         digest: String? = Bundle.main.object(forInfoDictionaryKey: "QUANTMicPackageSHA256") as? String) {
        destination = driver
        package = resources?.appendingPathComponent("QUANTMicrophone.pkg")
        self.digest = digest
    }

    var status: Status {
        var info = stat()
        guard lstat(destination.path, &info) == 0 else {
            guard errno == ENOENT else { return .conflict }
            return digest == nil ? .manual : .offered
        }
        let contents = destination.appendingPathComponent("Contents")
        let metadata = contents.appendingPathComponent("Info.plist")
        guard info.st_mode & S_IFMT == S_IFDIR,
              lstat(contents.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              lstat(metadata.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...1_048_576).contains(info.st_size),
              let data = try? Data(contentsOf: metadata),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == "org.quant-community.mac.virtual-mic.driver"
        else { return .conflict }
        return .installed
    }

    /// Check the build-time digest immediately before handing the bundle
    /// resource to Apple's Installer. This is a local integrity check only.
    func verifiedPackage() throws -> URL {
        var info = stat()
        guard status == .offered, let package, let digest,
              lstat(package.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...4_194_304).contains(info.st_size),
              let data = try? Data(contentsOf: package),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest
        else { throw QError("Could not verify the microphone installer. Refresh devices or rebuild QUANT.") }
        return package
    }
}
