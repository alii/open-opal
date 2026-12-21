import SwiftUI

@main
struct OpenOpalApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let camera = CameraModel()
    private let controls = MenuBarPanelController()

    private lazy var updates = AppUpdates { [camera] in
        camera.feeder.wantsFrames || camera.installer.status == .installing
            || (camera.installer.status == .installed && !camera.feeder.connected)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        controls.install(
            content: NSHostingController(
                rootView:
                    MenuBarFlyout(controller: controls, updates: updates).environment(camera)))
        updates.start()
        // An accessory app rarely becomes active, so refresh when shown instead.
        controls.onShow = { [camera] in camera.autoLaunch.refresh() }
        // `-showPanel float` or `-showPanel dock` opens the controls at launch,
        // for looking at the panel without clicking the menu bar icon.
        if let mode = UserDefaults.standard.string(forKey: "showPanel") {
            controls.show(floating: mode == "float")
        }
        Task { await camera.start() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        controls.shutdown()
        camera.stop()
    }
}
