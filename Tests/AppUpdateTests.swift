import Foundation

/// All bundles are fixtures. No network, disk image, real app or relaunch.
@main
struct AppUpdateTests {
    static func reject<T>(_ operation: () throws -> T) {
        do { _ = try operation(); fatalError("Expected rejection") } catch {}
    }

    static let executable = URL(fileURLWithPath: CommandLine.arguments[0])

    // Run a second installer against the locked target. Even if locking regresses,
    // it must stop before the exchange.
    static func contend(_ target: URL, _ other: URL) throws {
        let child = Process()
        child.executableURL = executable
        child.arguments = ["--contend", target.path, other.path]
        try child.run()
        child.waitUntilExit()
        precondition(child.terminationStatus == 0)
    }

    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        if args.count == 4, args[1] == "--contend" {
            let target = URL(fileURLWithPath: args[2]), other = URL(fileURLWithPath: args[3])
            var entered = false
            reject {
                try AppUpdate.install(other, at: target, replacing: 6, busy: { true },
                                      verify: { entered = true; throw AppUpdate.Failure.changed }, launch: {})
            }
            precondition(!entered)
            return
        }
        if args.count == 2, args[1] == "--ack" {
            FileHandle.standardOutput.write(Data([1]))
            _ = FileHandle.standardInput.readData(ofLength: 1)
            return
        }
        let release: [String: Any] = ["OpenOpalRelease": true, "CFBundleVersion": "6"]
        precondition(AppUpdates.releaseBuild(release, [:]) == 6)
        precondition(AppUpdates.releaseBuild(release, ["OPENOPAL_NO_UPDATES": "1"]) == nil)
        precondition(AppUpdates.releaseBuild(["CFBundleVersion": "8"], [:]) == nil)
        let fs = FileManager.default
        let work = fs.temporaryDirectory.appending(path: UUID().uuidString)
        try fs.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: work) }
        let file = work.appending(path: "fixture.dmg")
        let hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        let json = """
        {"build":7,"version":"0.3.2","files":{"OpenOpal-v0.3.2.dmg":{"size":3,"sha256":"\(hash)"}}}
        """
        func parse(_ s: String, _ build: Int = 6) throws -> AppUpdate? {
            try AppUpdate.newer(Data(s.utf8), than: build)
        }
        let next = try parse(json)!
        precondition(next.download.absoluteString == "https://github.com/alii/open-opal/releases/download/v0.3.2/OpenOpal-v0.3.2.dmg")
        let same = try parse(json, 7), older = try parse(json, 8)
        precondition(same == nil && older == nil)
        for invalid in ["<html>", "{}", json.replacingOccurrences(of: hash, with: "bad"),
                        json.replacingOccurrences(of: "0.3.2", with: "../bad"),
                        json.replacingOccurrences(of: "OpenOpal-v", with: "Other-v"),
                        json.replacingOccurrences(of: ":3,", with: ":0,")] {
            reject { try parse(invalid) }
        }
        try Data("abc".utf8).write(to: file)
        try next.verifyDownload(file)
        for invalid in ["", "ab", "abcd", "xyz"] {
            try Data(invalid.utf8).write(to: file)
            reject { try next.verifyDownload(file) }
        }

        let missing = work.appending(path: "missing")
        do {
            _ = try await AppUpdates.handoff(missing, [], busy: { false })
            fatalError("Missing helper accepted")
        } catch {}
        for busy in [true, false] {
            let started = try await AppUpdates.handoff(executable, ["--ack"], busy: { busy })
            precondition(started != busy)
        }
        reject { try AppUpdate.verifyPublisher(file, image: true) }
        let target = work.appending(path: "old.app")
        let staged = work.appending(path: "new.app")
        func bundles(_ app: URL) -> [(URL, String)] {
            let contents = app.appending(path: "Contents")
            let camera = "Library/SystemExtensions/" + AppUpdate.host + ".camera.systemextension/Contents"
            return [(contents, ""), (contents.appending(path: camera), ".camera"),
                    (contents.appending(path: "Library/LoginItems/OpenOpalLauncher.app/Contents"), ".launcher")]
        }
        func write(_ folder: URL, _ id: String, minimum: String = "14.0",
                   build: String = "7", version: String = "0.3.2") throws {
            try fs.createDirectory(at: folder, withIntermediateDirectories: true)
            let values = ["CFBundleIdentifier": id, "CFBundleVersion": build,
                          "CFBundleShortVersionString": version, "LSMinimumSystemVersion": minimum]
            try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
                .write(to: folder.appending(path: "Info.plist"))
        }
        try write(target.appending(path: "Contents"), AppUpdate.host, build: "6")
        for (folder, suffix) in bundles(staged) {
            reject { try next.verifyVersions(staged) }
            try write(folder, AppUpdate.host + suffix)
        }
        reject { try next.verifyApp(staged) }
        try next.verifyVersions(staged)
        let system = OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: 1)
        for (folder, suffix) in bundles(staged) {
            let id = AppUpdate.host + suffix
            for minimum in ["15", "14.3", "14.2.2", "14..0", "x", ""] {
                try write(folder, id, minimum: minimum)
                reject { try next.verifyVersions(staged, system: system) }
            }
            try write(folder, id, minimum: "14.2.1")
            try next.verifyVersions(staged, system: system)
            try write(folder, id, build: "5")
            reject { try next.verifyVersions(staged) }
            try write(folder, id)
            try next.verifyVersions(staged, system: system)
        }

        let other = work.appending(path: "other.app")
        try fs.copyItem(at: staged, to: other)
        do {
            _ = try AppUpdate.install(staged, at: target, replacing: 6, busy: { false },
                                  verify: { try contend(target, other) }) {
                try contend(target, other)
                try AppUpdate.confirmLaunch(wait: { _, done in done() }, running: { false }, ready: { false })
            }
            fatalError("Accepted a launch timeout")
        } catch AppUpdate.Failure.launchFailed {}
        let rolledBack = try AppUpdate.info(target)
        precondition(rolledBack["CFBundleVersion"] == "6")
        var samples = [true, false, true], live = false
        try AppUpdate.confirmLaunch(wait: { _, test in live = samples.removeFirst(); return test() },
                                    running: { live }, ready: { live })
        precondition(samples.isEmpty)

        final class Feed {
            var manifest: String?
            var attempts = 0
            var busy = false
            var fail = false
        }
        let feed = Feed()
        feed.manifest = json
        let prepared = work.appending(path: "prepared.app")
        let updates = AppUpdates(current: 6, busy: { feed.busy }, fetch: {
            guard let manifest = feed.manifest else { throw URLError(.notConnectedToInternet) }
            return Data(manifest.utf8)
        }, prepare: { release in
            feed.attempts += 1
            if feed.fail { throw URLError(.networkConnectionLost) }
            if release.build == 8 {
                for (folder, suffix) in bundles(other) {
                    try write(folder, AppUpdate.host + suffix, build: "8", version: release.version)
                }
                try release.verifyVersions(other)
                return other
            }
            try fs.copyItem(at: staged, to: prepared)
            return prepared
        })
        await updates.refresh(manual: false)
        precondition(updates.state == .ready && !updates.hidden)
        feed.busy = true
        updates.restart()
        precondition(updates.state == .busy)
        feed.busy = false
        updates.later()
        await updates.refresh(manual: false)
        precondition(updates.hidden && feed.attempts == 1)
        feed.manifest = nil
        await updates.refresh(manual: true)
        precondition(updates.state == .ready && !updates.hidden && updates.version == "0.3.2")
        feed.manifest = json
        try fs.removeItem(at: prepared)
        await updates.refresh(manual: true)
        precondition(updates.state == .ready && feed.attempts == 2)
        updates.later()
        feed.manifest = json.replacingOccurrences(of: ":7,", with: ":8,")
            .replacingOccurrences(of: "0.3.2", with: "0.3.3")
        feed.fail = true
        await updates.refresh(manual: false)
        precondition(updates.hidden && updates.version == "0.3.2" && feed.attempts == 3)
        feed.fail = false
        await updates.refresh(manual: false)
        precondition(!updates.hidden && updates.version == "0.3.3" && updates.state == .ready)
        precondition(!fs.fileExists(atPath: prepared.path))
        await updates.refresh(manual: true)
        precondition(feed.attempts == 4)
        let count = Int(CommandLine.arguments.dropFirst().first ?? "1") ?? 1
        for _ in 0..<count {
            let idle = { false }
            let blocked = try AppUpdate.install(staged, at: target, replacing: 6,
                                                busy: { true }, verify: {}, launch: { fatalError() })
            precondition(!blocked)
            reject { try AppUpdate.install(staged, at: target, replacing: 5, busy: idle, verify: {}, launch: {}) }
            reject { try AppUpdate.install(file.appending(path: "missing"), at: target,
                                           replacing: 6, busy: idle, verify: {}, launch: {}) }
            reject { try AppUpdate.install(staged, at: target, replacing: 6, busy: idle, verify: {}) {
                throw CocoaError(.executableNotLoadable)
            } }
            let restored = try AppUpdate.info(target)
            precondition(restored["CFBundleVersion"] == "6")
            let success = try AppUpdate.install(staged, at: target, replacing: 6, busy: idle, verify: {}, launch: {})
            let installed = try AppUpdate.info(target)
            precondition(success && installed["CFBundleVersion"] == "7")
            try fs.moveItem(at: staged, to: work.appending(path: "tmp"))
            try fs.moveItem(at: target, to: staged)
            try fs.moveItem(at: work.appending(path: "tmp"), to: target)
        }
        print("Manifest, hash, unsigned app rejection and \(count) install cycles passed")
    }
}
