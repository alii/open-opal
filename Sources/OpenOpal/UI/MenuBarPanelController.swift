import AppKit
import SwiftUI

/// One persistent panel owns the controls in both presentations.
@MainActor
@Observable
final class MenuBarPanelController: NSObject, NSWindowDelegate {
    private(set) var isFloating = false
    private(set) var snapReady = false
    private(set) var anchorOffset: CGFloat = 200
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var panel: ControlsPanel!
    private var clickMonitor: Any?
    private var isDragging = false
    /// When the docked panel last hid itself because a click landed elsewhere.
    private var autoHiddenAt = Date.distantPast
    /// Set when the panel is opened at launch for a look, so it stays up
    /// without focus until the menu bar icon is used.
    private var staysOpen = false
    private var floatingSize = NSSize(width: 1180, height: 528)
    private static let dockedSize = NSSize(width: 380, height: 580)
    private static let floatingMinSize = NSSize(width: 860, height: 440)
    /// Called whenever the controls are brought on screen.
    var onShow: (() -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?

    func install(content: NSViewController) {
        let panel = ControlsPanel(
            contentRect: NSRect(origin: .zero, size: Self.dockedSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.panel = panel
        panel.onVisibilityChanged = { [weak self] visible in
            self?.onVisibilityChanged?(visible)
        }
        panel.title = "Open Opal"
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.minSize = Self.dockedSize
        panel.contentViewController = content
        panel.delegate = self
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "camera.aperture", accessibilityDescription: "Open Opal")
            button.target = self
            button.action = #selector(toggle)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Open Opal controls"
        }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                // A floating window stays put, like any other window.
                guard let self, !self.isDragging, !self.isFloating, !self.staysOpen else { return }
                // WindowServer can consume resize-edge clicks before AppKit.
                guard !self.panel.frame.insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation) else { return }
                self.hideAfterClickElsewhere()
            }
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(screenChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    private var anchor: NSRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    @objc private func toggle() {
        // An accessory app has no Dock icon to quit from, so right-click is
        // the way out that does not depend on the panel.
        if NSApp.currentEvent?.type == .rightMouseUp {
            showMenu()
            return
        }
        staysOpen = false
        // A click on the icon first takes focus from the docked panel, which
        // hides it. Without this check the same click then opened it again, so
        // the icon could never close the panel.
        if !isFloating, !panel.isVisible, Date().timeIntervalSince(autoHiddenAt) < 0.4 { return }
        if panel.isVisible && !isFloating {
            panel.orderOut(nil)
        } else {
            if !isFloating { positionAtStatusItem() }
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(panel)
            onShow?()
        }
    }

    private func showMenu() {
        guard let button = statusItem.button else { return }
        let menu = NSMenu()
        menu.addItem(withTitle: "Quit Open Opal", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    func detach() {
        guard !isFloating else { return }
        isFloating = true
        panel.styleMask.insert(.resizable)
        growToFloatingSize()
    }

    /// The floating window is much bigger than the docked panel: it has the
    /// large picture and every setting. Keep the top edge where it was and stay
    /// on screen.
    private func growToFloatingSize() {
        panel.minSize = Self.floatingMinSize
        let top = panel.frame.maxY
        let screen = panel.screen?.visibleFrame ?? panel.frame
        let size = NSSize(width: min(floatingSize.width, screen.width),
                          height: min(floatingSize.height, screen.height))
        let x = max(screen.minX, min(panel.frame.midX - size.width / 2, screen.maxX - size.width))
        panel.setFrame(
            NSRect(x: x, y: max(screen.minY, min(top, screen.maxY) - size.height),
                   width: size.width, height: size.height),
            display: true, animate: true)
    }

    func dock() {
        if isFloating, panel.frame.width >= Self.floatingMinSize.width { floatingSize = panel.frame.size }
        isFloating = false
        snapReady = false
        statusItem.button?.highlight(false)
        panel.styleMask.remove(.resizable)
        panel.minSize = Self.dockedSize
        positionAtStatusItem()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(panel)
        onShow?()
    }

    func hide() { panel.orderOut(nil) }

    /// Bring the controls up without a click on the menu bar icon.
    func show(floating: Bool) {
        show(floating: floating, positionAttemptsRemaining: 40)
    }

    private func show(floating: Bool, positionAttemptsRemaining: Int) {
        guard positionAtStatusItem() else {
            guard positionAttemptsRemaining > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.show(floating: floating,
                           positionAttemptsRemaining: positionAttemptsRemaining - 1)
            }
            return
        }
        panel.makeKeyAndOrderFront(nil)
        onShow?()
        if floating { detach() } else { staysOpen = true }
    }

    func drag(with event: NSEvent) {
        guard !isDragging else { return }
        isDragging = true
        // Keep the grab point stable. Resizing is available after detaching.
        isFloating = true
        panel.styleMask.insert(.resizable)
        let startMouse = panel.convertPoint(toScreen: event.locationInWindow)
        let startOrigin = panel.frame.origin
        panel.disableCursorRects()
        NSCursor.closedHand.push()
        defer {
            NSCursor.pop()
            panel.enableCursorRects()
            if let content = panel.contentView { panel.invalidateCursorRects(for: content) }
        }
        while let next = panel.nextEvent(
            matching: [.leftMouseDragged, .leftMouseUp],
            until: .distantFuture, inMode: .eventTracking, dequeue: true) {
            let mouse = NSEvent.mouseLocation
            panel.setFrameOrigin(NSPoint(
                x: startOrigin.x + mouse.x - startMouse.x,
                y: startOrigin.y + mouse.y - startMouse.y))
            updateSnapTarget(at: mouse)
            NSCursor.closedHand.set()
            if next.type == .leftMouseUp { break }
        }
        isDragging = false
        if snapReady {
            dock()
        } else {
            // Dragged off the menu bar: it was still the small docked panel.
            if panel.frame.width < Self.floatingMinSize.width { growToFloatingSize() }
            screenChanged()
        }
        snapReady = false
        statusItem.button?.highlight(false)
    }

    private func updateSnapTarget(at mouse: NSPoint) {
        guard anchor != nil,
            let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
        else {
            snapReady = false
            statusItem.button?.highlight(false)
            return
        }
        snapReady = Self.shouldDock(
            panelFrame: panel.frame, screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame, wasReady: snapReady)
        statusItem.button?.highlight(snapReady)
    }

    static func shouldDock(panelFrame: NSRect, screenFrame: NSRect,
                           visibleFrame: NSRect, wasReady: Bool) -> Bool {
        // Use the window's top edge, not the pointer or the icon's position.
        // A wider release zone keeps the hint steady near the boundary.
        let distance: CGFloat = wasReady ? 56 : 32
        return visibleFrame.maxY < screenFrame.maxY
            && panelFrame.maxX > screenFrame.minX && panelFrame.minX < screenFrame.maxX
            && panelFrame.maxY >= visibleFrame.maxY - distance
            && panelFrame.maxY <= screenFrame.maxY + distance
    }

    @discardableResult
    private func positionAtStatusItem() -> Bool {
        guard let anchor,
            let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }),
            anchor.midY >= screen.visibleFrame.maxY
        else { return false }
        let visible = screen.visibleFrame
        let width = min(Self.dockedSize.width, visible.width)
        let height = min(Self.dockedSize.height, visible.height - 8)
        panel.setFrame(
            NSRect(
                x: max(visible.minX, min(anchor.midX - width / 2, visible.maxX - width)),
                y: visible.maxY - height - 4, width: width, height: height), display: true)
        anchorOffset = anchor.midX - panel.frame.minX
        return true
    }

    @objc private func screenChanged() {
        guard isFloating else {
            if panel.isVisible { positionAtStatusItem() }
            return
        }
        guard let screen = panel.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        var frame = panel.frame
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.origin.x = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
        frame.origin.y = max(visible.minY, min(frame.minY, visible.maxY - frame.height))
        panel.setFrame(frame, display: true)
    }

    func windowDidResignKey(_ notification: Notification) {
        if !isDragging && !isFloating && !staysOpen { hideAfterClickElsewhere() }
    }

    private func hideAfterClickElsewhere() {
        guard panel.isVisible else { return }
        autoHiddenAt = Date()
        panel.orderOut(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hide()
        return false
    }

    func shutdown() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        NotificationCenter.default.removeObserver(self)
        NSStatusBar.system.removeStatusItem(statusItem)
        panel.orderOut(nil)
    }
}

private final class ControlsPanel: NSPanel {
    var onVisibilityChanged: ((Bool) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        super.makeKeyAndOrderFront(sender)
        onVisibilityChanged?(true)
    }

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        onVisibilityChanged?(false)
    }

    override func cancelOperation(_ sender: Any?) { orderOut(nil) }
}

struct PanelDragHandle: NSViewRepresentable {
    let controller: MenuBarPanelController

    func makeNSView(context: Context) -> DragView { DragView(controller: controller) }
    func updateNSView(_ nsView: DragView, context: Context) {}

    final class DragView: NSView {
        let controller: MenuBarPanelController
        init(controller: MenuBarPanelController) {
            self.controller = controller
            super.init(frame: .zero)
            toolTip = "Drag to float. Bring the window's top edge near the menu bar and release to dock."
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            guard let next = window?.nextEvent(
                matching: [.leftMouseDragged, .leftMouseUp],
                until: .distantFuture, inMode: .eventTracking, dequeue: true),
                next.type == .leftMouseDragged else { return }
            controller.drag(with: event)
        }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    }
}
