import AppKit
import Observation

@MainActor @Observable
final class AppUpdates {
    enum State { case idle, checking, downloading, current, failed, manual, incompatible, ready, busy, installing }
    private(set) var state = State.idle
    private(set) var hidden = false
    private(set) var version = ""
    private var staged: (release: AppUpdate, app: URL)?
    private var dismissed: Int?
    private var presented: Int?
    private let busy: () -> Bool
    private let current: Int?
    private let fetch: @MainActor () async throws -> Data
    private let prepare: @MainActor (AppUpdate) async throws -> URL
    var enabled: Bool { current != nil }
    var working: Bool { state == .checking || state == .downloading || state == .installing }

    convenience init(busy: @escaping () -> Bool) {
        let current = Self.releaseBuild(Bundle.main.infoDictionary ?? [:], ProcessInfo.processInfo.environment)
        self.init(current: current, busy: busy, fetch: {
            let url = AppUpdate.releases.appending(path: "latest/download/latest.json")
            let file = try await Transfer.download(url, limit: 65536)
            defer { try? FileManager.default.removeItem(at: file) }
            return try Data(contentsOf: file)
        }, prepare: { release in
            let app = Bundle.main.bundleURL
            guard app.path == AppUpdate.target.path,
                  FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path)
            else { throw CocoaError(.fileWriteNoPermission) }
            let file = try await Transfer.download(release.download, limit: release.files[release.name]!.size)
            defer { try? FileManager.default.removeItem(at: file) }
            return try await Task.detached(priority: .utility) {
                try release.stage(file, beside: app)
            }.value
        })
    }

    init(current: Int?, busy: @escaping () -> Bool, fetch: @escaping @MainActor () async throws -> Data,
         prepare: @escaping @MainActor (AppUpdate) async throws -> URL) {
        self.current = current
        self.busy = busy
        self.fetch = fetch
        self.prepare = prepare
    }

    static func releaseBuild(_ info: [String: Any], _ environment: [String: String]) -> Int? {
        guard info["OpenOpalRelease"] as? Bool == true,
              let number = info["CFBundleVersion"] as? String, let build = Int(number), build > 0,
              environment["OPENOPAL_NO_UPDATES"] != "1" else { return nil }
        return build
    }

    func start() {
        guard enabled else { return }
        Task {
            try? await Task.sleep(for: .seconds(20))
            while !Task.isCancelled {
                await refresh(manual: false)
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    func later() {
        dismissed = presented
        hidden = true
    }

    func check() { Task { await refresh(manual: true) } }

    private func discard() {
        guard let staged else { return }
        self.staged = nil
        try? FileManager.default.removeItem(at: staged.app)
        _ = rmdir(staged.app.deletingLastPathComponent().path)
    }

    func refresh(manual: Bool) async {
        guard let current, !working, manual || !busy() else { return }
        state = .checking
        hidden = !manual
        presented = nil
        if let staged, (try? staged.release.verifyVersions(staged.app)) == nil { discard() }
        do {
            guard let release = try AppUpdate.newer(await fetch(), than: current) else {
                discard()
                state = manual ? .current : .idle
                return
            }
            presented = release.build
            version = release.version
            hidden = !manual && dismissed == release.build
            if staged?.release.build != release.build || staged?.release.version != release.version {
                state = .downloading
                let prepared = try await prepare(release)
                discard()
                staged = (release, prepared)
            }
            state = .ready
        } catch AppUpdate.Failure.incompatible {
            state = .incompatible
        } catch CocoaError.fileWriteNoPermission {
            state = .manual
        } catch {
            // Keep a known good build available through an outage.
            if let staged {
                presented = staged.release.build
                version = staged.release.version
                hidden = !manual && dismissed == presented
                state = .ready
            } else {
                state = .failed
            }
        }
    }

    func restart() {
        guard let staged, let current, state == .ready || state == .busy else { return }
        guard !busy() else { state = .busy; return }
        state = .installing
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try staged.release.verifyApp(staged.app)
                }.value
                let helper = AppUpdate.target.appending(path: "Contents/Helpers/OpenOpalUpdate")
                let args = [staged.app.path, String(current), String(staged.release.build), staged.release.version]
                guard try await Self.handoff(helper, args, busy: busy) else { state = .busy; return }
                NSApp.terminate(nil)
            } catch {
                discard()
                state = .failed
            }
        }
    }

    // A helper that fails to start must never cause us to quit. EOF cancels the install.
    static func handoff(_ helper: URL, _ args: [String], busy: () -> Bool) async throws -> Bool {
        let task = Process(), reply = Pipe(), consent = Pipe()
        task.executableURL = helper
        task.arguments = args
        task.standardOutput = reply
        task.standardInput = consent
        let writer = consent.fileHandleForWriting
        defer { try? writer.close() }
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw AppUpdate.Failure.launchFailed }
        try task.run()
        let ready = await Task.detached { [reader = reply.fileHandleForReading] in
            var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            return poll(&fd, 1, 5000) == 1 && (try? reader.read(upToCount: 1)) == Data([1])
        }.value
        guard ready, task.isRunning else { throw AppUpdate.Failure.launchFailed }
        guard !busy() else { return false }
        try writer.write(contentsOf: Data([1]))
        return true
    }
}

private final class Transfer: NSObject, URLSessionDownloadDelegate {
    let limit: Int
    init(_ limit: Int) { self.limit = limit }

    static func download(_ url: URL, limit: Int) async throws -> URL {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = limit <= 65536 ? 60 : 600
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (file, response) = try await session.download(from: url, delegate: Transfer(limit))
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit else {
            try? FileManager.default.removeItem(at: file)
            throw URLError(.badServerResponse)
        }
        return file
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytes: Int64, totalBytesWritten total: Int64,
                    totalBytesExpectedToWrite expected: Int64) {
        if total > limit || expected > limit { downloadTask.cancel() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
}
