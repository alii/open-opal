import CryptoKit
import Foundation
import Darwin

/// latest.json is a release asset, so checking it doesn't spend GitHub API quota.
/// Never take a download URL, path or command from the manifest.
struct AppUpdate: Decodable, Sendable {
    struct File: Decodable, Sendable {
        let size: Int
        let sha256: String
    }

    static let releases = URL(string: "https://github.com/alii/open-opal/releases")!
    let build: Int
    let version: String
    let files: [String: File]
    var name: String { "OpenOpal-v\(version).dmg" }
    var download: URL { Self.releases.appending(path: "download/v\(version)/\(name)") }

    static func newer(_ data: Data, than current: Int) throws -> Self? {
        let release = try JSONDecoder().decode(Self.self, from: data)
        guard release.build > current else { return nil }
        guard release.version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil,
              let file = release.files[release.name],
              (1...512_000_000).contains(file.size),
              file.sha256.wholeMatch(of: /[a-f0-9]{64}/) != nil
        else { throw URLError(.cannotParseResponse) }
        return release
    }

    func verifyDownload(_ url: URL) throws {
        guard let file = files[name],
              try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == file.size
        else { throw URLError(.cannotDecodeContentData) }
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == file.sha256 else { throw URLError(.cannotDecodeContentData) }
    }

    enum Failure: Error { case incompatible, changed, launchFailed }
    static let host = "sh.alistair.open-opal"
    static let target = URL(fileURLWithPath: "/Applications/OpenOpal.app")

    // Require the publisher independently of the hash in latest.json.
    static func verifyPublisher(_ file: URL, image: Bool = false) throws {
        let id = image ? host + ".dmg" : host
        let requirement = "identifier \"\(id)\" and anchor apple generic"
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + #" and certificate leaf[subject.OU] = "RD994J874S""#
        guard try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
        else { throw Failure.changed }
        try run("/usr/bin/codesign", ["--verify", "--strict", "-R=" + requirement, file.path])
        if !image {
            try run("/usr/bin/codesign", ["--verify", "--strict", "--deep", file.path])
        }
        let policy = image ? ["open", "--context", "context:primary-signature"] : ["execute"]
        try run("/usr/sbin/spctl", ["--assess", "--type"] + policy + [file.path])
    }

    func verifyApp(_ app: URL) throws {
        try Self.verifyPublisher(app)
        try verifyVersions(app)
        let helper = app.appending(path: "Contents/Helpers/OpenOpalUpdate")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw Failure.changed }
    }

    static func compatible(_ minimum: String, with system: OperatingSystemVersion) -> Bool {
        let fields = minimum.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(fields.count),
              fields.allSatisfy({ $0.wholeMatch(of: /[0-9]+/) != nil && Int($0) != nil })
        else { return false }
        let required = fields.compactMap { Int($0) } + [0, 0]
        return ![system.majorVersion, system.minorVersion, system.patchVersion]
            .lexicographicallyPrecedes(required.prefix(3))
    }

    // The login item and extension ship in the host and use its release numbers.
    func verifyVersions(_ app: URL, system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) throws {
        let host = Self.host
        let camera = app.appending(path: "Contents/Library/SystemExtensions/\(host).camera.systemextension")
        let helper = app.appending(path: "Contents/Library/LoginItems/OpenOpalLauncher.app")
        for (bundle, id) in [(app, host), (camera, host + ".camera"), (helper, host + ".launcher")] {
            let info = try Self.info(bundle)
            guard info["CFBundleIdentifier"] == id, info["CFBundleVersion"] == String(build),
                  info["CFBundleShortVersionString"] == version else { throw Failure.changed }
            if let minimum = info["LSMinimumSystemVersion"] {
                guard Self.compatible(minimum, with: system) else { throw Failure.incompatible }
            } else if bundle == app {
                throw Failure.incompatible
            }
        }
    }

    static func info(_ app: URL) throws -> [String: String] {
        let data = try Data(contentsOf: app.appending(path: "Contents/Info.plist"))
        let dict = try PropertyListSerialization.propertyList(from: data, format: nil)
        return (dict as? [String: Any])?.compactMapValues { $0 as? String } ?? [:]
    }

    private static func run(_ tool: String, _ args: [String]) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = args
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
    }

    /// Use a private directory on the installation volume for an atomic exchange.
    func stage(_ dmg: URL, beside app: URL) throws -> URL {
        let fs = FileManager.default
        let dir = try fs.url(for: .itemReplacementDirectory, in: .userDomainMask,
                             appropriateFor: app, create: true)
        let image = dir.appending(path: name)
        defer { try? fs.removeItem(at: image); _ = rmdir(dir.path) }
        try fs.moveItem(at: dmg, to: image)
        try verifyDownload(image)
        try Self.verifyPublisher(image, image: true)
        let mount = dir.appending(path: "volume")
        let staged = dir.appending(path: "OpenOpal.app")
        var keep = false
        var mounted = false
        defer {
            if mounted { try? Self.run("/usr/bin/hdiutil", ["detach", mount.path]) }
            if !keep { try? fs.removeItem(at: staged) }
        }
        try Self.run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen",
                                          "-mountpoint", mount.path, image.path])
        mounted = true
        try fs.copyItem(at: mount.appending(path: "OpenOpal.app"), to: staged)
        try Self.run("/usr/bin/hdiutil", ["detach", mount.path])
        mounted = false
        try verifyApp(staged)
        keep = true
        return staged
    }

    // A system extension upgrade can restart the new app once more. Allow
    // a gap between instances and never roll back over a live process.
    static func confirmLaunch(wait: @escaping (TimeInterval, () -> Bool) -> Bool,
                              running: () -> Bool, ready: () -> Bool) throws {
        guard wait(8, ready) || running() else { throw Failure.launchFailed }
        if wait(2, { !running() }) {
            guard wait(8, ready) || running() else { throw Failure.launchFailed }
        }
    }

    // Lock both bundles across the exchange. Locking the original alone would
    // allow another installer to lock the new target while launch is pending.
    private static func lock(_ app: URL) throws -> FileHandle {
        let path = app.appending(path: "Contents/Info.plist").path
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.changed }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.changed }
        return handle
    }

    private static func sameFile(_ lock: FileHandle, _ app: URL) -> Bool {
        var a = stat(), b = stat()
        return fstat(lock.fileDescriptor, &a) == 0 &&
            lstat(app.appending(path: "Contents/Info.plist").path, &b) == 0 &&
            a.st_ino == b.st_ino && a.st_dev == b.st_dev
    }

    static func install(_ staged: URL, at target: URL, replacing build: Int,
                        busy: () -> Bool, verify: () throws -> Void,
                        launch: () throws -> Void) throws -> Bool {
        let old = try lock(target), new = try lock(staged)
        defer { try? old.close(); try? new.close() }
        try verify()
        guard sameFile(old, target), sameFile(new, staged) else { throw Failure.changed }
        let original = try info(target)
        guard original["CFBundleIdentifier"] == host,
              original["CFBundleVersion"] == String(build),
              try target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
        else { throw CocoaError(.fileReadCorruptFile) }
        guard !busy() else { return false }
        try exchange(staged, target)
        do { try launch() }
        catch {
            guard sameFile(new, target), sameFile(old, staged) else { throw Failure.changed }
            try exchange(staged, target)
            throw error
        }
        return true
    }

    private static func exchange(_ a: URL, _ b: URL) throws {
        guard renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
