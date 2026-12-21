import AppKit

/// Small, separately signed executable. No dependency on the running app's
/// resources or dynamic libraries while the two bundles exchange places.
@main @MainActor
enum Relaunch {
    static func main() {
        let args = CommandLine.arguments
        guard args.count == 5, let old = Int(args[2]), let build = Int(args[3]), build > old,
              let parent = NSRunningApplication(processIdentifier: getppid()),
              parent.bundleURL?.path == AppUpdate.target.path, parent.bundleIdentifier == AppUpdate.host
        else { return }
        let staged = URL(fileURLWithPath: args[1])
        let candidate = AppUpdate(build: build, version: args[4], files: [:])
        // The host checks camera use one last time after this acknowledgement.
        FileHandle.standardOutput.write(Data([1]))
        guard FileHandle.standardInput.readData(ofLength: 1) == Data([1]),
              wait(30, until: { parent.isTerminated }) else { return }
        do {
            let installed = try AppUpdate.install(staged, at: AppUpdate.target, replacing: old, busy: running,
                verify: {
                    try AppUpdate.verifyPublisher(AppUpdate.target)
                    try candidate.verifyApp(staged)
                }, launch: launch)
            if installed, ready(), (try? AppUpdate.info(staged)["CFBundleVersion"]) == String(old) {
                try? FileManager.default.removeItem(at: staged)
                _ = rmdir(staged.deletingLastPathComponent().path)
            }
        } catch {
            // install() restores the previous bundle before propagating a launch error.
            NSLog("Open Opal update failed: %@", error.localizedDescription)
            if !running(), (try? AppUpdate.verifyPublisher(AppUpdate.target)) != nil,
               (try? AppUpdate.info(AppUpdate.target)["CFBundleVersion"]) == String(old) {
                try? launch()
            }
        }
    }

    static func instance() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: AppUpdate.host)
            .first { !$0.isTerminated && $0.bundleURL?.path == AppUpdate.target.path }
    }

    static func running() -> Bool { instance() != nil }
    static func ready() -> Bool { instance()?.isFinishedLaunching == true }

    static func wait(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !done() {
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        }
        return true
    }

    static func launch() throws {
        let options = NSWorkspace.OpenConfiguration()
        options.activates = false
        let result = LaunchResult()
        NSWorkspace.shared.openApplication(at: AppUpdate.target, configuration: options) { _, _ in
            Task { @MainActor in
                result.finished = true
            }
        }
        _ = wait(30) { result.finished }
        try AppUpdate.confirmLaunch(wait: wait, running: running, ready: ready)
    }

    @MainActor private final class LaunchResult {
        var finished = false
    }
}
