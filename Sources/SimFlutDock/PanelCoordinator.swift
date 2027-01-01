import AppKit
import Combine
import SimFlutDockCore
import SwiftUI

final class ControlPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    private var trackingMenus: [NSMenu] = []
    private var menuObservations: Set<AnyCancellable> = []

    func observeMenus() {
        NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification).sink { [weak self] note in
            guard let self, self.isVisible, let menu = note.object as? NSMenu else { return }
            self.trackingMenus.append(menu)
        }.store(in: &menuObservations)
        NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification).sink { [weak self] note in
            guard let menu = note.object as? NSMenu else { return }
            self?.trackingMenus.removeAll { $0 === menu }
        }.store(in: &menuObservations)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification).sink {
            [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                app.processIdentifier != ProcessInfo.processInfo.processIdentifier
            else { return }
            self?.dismissMenus()
        }.store(in: &menuObservations)
    }

    private func dismissMenus() {
        let menus = trackingMenus
        trackingMenus.removeAll()
        for menu in menus.reversed() { menu.cancelTrackingWithoutAnimation() }
    }

    override func orderOut(_ sender: Any?) {
        dismissMenus()
        super.orderOut(sender)
    }

    func bringToFront() {
        // Raise once at the ordinary window level; subsequent windows can cover it.
        level = .normal
        makeKeyAndOrderFront(nil)
        orderFrontRegardless()
    }

    func showIfNeeded() {
        // Reordering a visible panel can interrupt its popover's presentation.
        if !isVisible { orderFrontRegardless() }
    }

    static func settingsOwnFocus(_ settings: NSWindow, keyWindow: NSWindow?) -> Bool {
        guard settings.isVisible, !settings.isMiniaturized else { return false }
        // App activation also happens when a companion popover takes focus.
        // Only settings and its sheets should hide the companion panel.
        var window = keyWindow
        while let current = window {
            if current === settings { return true }
            window = current.sheetParent ?? current.parent
        }
        return false
    }
}

final class ProjectsPopover: NSPopover, NSPopoverDelegate {
    private var monitors: [Any] = []
    private var openedAt: TimeInterval = 0
    private var closing = false

    func show(from button: NSView) {
        delegate = self
        // Use one dismissal path. A transient popover can close independently
        // on mouse-down before the status button handles mouse-up.
        behavior = .applicationDefined
        animates = false
        // A status item can be clicked while another application owns keyboard focus.
        // Let AppKit choose the popover's first responder during presentation.
        if NSApp.activationPolicy() == .accessory && !NSApp.isActive { NSApp.activate() }
        openedAt = ProcessInfo.processInfo.systemUptime
        show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        guard isShown, let window = contentViewController?.view.window else { return }
        window.animationBehavior = .none
        // Keep the window hit-testable while the content fades in.
        contentViewController?.view.alphaValue = 0
        fade(window, visible: true)

        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let handleClick: (NSEvent) -> Void = { [weak self, weak button, weak window] event in
            guard let self, let window, event.timestamp > self.openedAt else { return }
            // The menu bar may deliver mouse-down through another window.
            // Leave the entire click on the icon to the button's mouse-up action.
            if let button, let host = button.window {
                if event.window === host { return }
                let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
                if host.convertToScreen(button.convert(button.bounds, to: nil)).contains(point) { return }
            }
            var target = event.window
            while let current = target {
                if current === window { return }
                target = current.sheetParent ?? current.parent
            }
            self.dismiss()
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: clicks) { event in
            handleClick(event)
            return event
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: handleClick)
        monitors = [local, global].compactMap { $0 }
    }

    func toggleWhileShown() {
        guard closing, let window = contentViewController?.view.window else {
            dismiss()
            return
        }
        openedAt = ProcessInfo.processInfo.systemUptime
        fade(window, visible: true)
    }

    func dismiss() {
        guard isShown, !closing else { return }
        guard let window = contentViewController?.view.window else {
            close()
            return
        }
        fade(window, visible: false)
    }

    private func fade(_ window: NSWindow, visible: Bool) {
        guard let content = contentViewController?.view else { return }
        closing = !visible
        window.ignoresMouseEvents = !visible
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            if visible { content.alphaValue = 1 } else { close() }
            return
        }
        let opening = openedAt
        NSAnimationContext.runAnimationGroup { context in
            context.duration = visible ? 0.13 : 0.10
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            content.animator().alphaValue = visible ? 1 : 0
        } completionHandler: { [weak self] in
            guard !visible else { return }
            // Closing a window from a Core Animation commit can interrupt SwiftUI focus changes.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.closing, self.openedAt == opening else { return }
                self.close()
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        closing = false
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }
}

@MainActor final class PanelCoordinator: NSObject, NSWindowDelegate {
    let panel: ControlPanel
    private let model: AppModel
    private var observations: Set<AnyCancellable> = []
    private var positioning = false
    private var positionedOrigin: CGPoint?
    private var attachedWindow: SimulatorWindow?
    private var dragAnchor: (window: SimulatorWindow, windowOrigin: CGPoint, panelOrigin: CGPoint)?
    private var dragging = false
    private var allowWithoutSimulator = false
    private var lastTargetID: String?
    private var lastFocusedSimulator: UUID?
    private var automaticBinding = AutomaticPanelBinding()
    private weak var statusButton: NSStatusBarButton?
    private weak var settingsWindow: NSWindow?
    init(model: AppModel) {
        self.model = model
        panel = ControlPanel(
            contentRect: CGRect(x: 200, y: 200, width: 344, height: 48), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        super.init()
        panel.title = "SimFlutDock"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = false
        panel.level = .normal
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        model.dragPanel = { [weak self] event in self?.drag(with: event) }
        panel.contentView = NSHostingView(rootView: PanelView(model: model))
        panel.delegate = self
        panel.observeMenus()
        if UserDefaults.standard.object(forKey: "freePanelX") != nil {
            panel.setFrameOrigin(
                CGPoint(
                    x: UserDefaults.standard.double(forKey: "freePanelX"),
                    y: UserDefaults.standard.double(forKey: "freePanelY")))
        }
        model.hidePanel = { [weak self] in self?.hide() }
        model.launchRequested.sink { [weak self] in
            guard let self, self.panel.isVisible else { return }
            self.hide(persist: false)
        }.store(in: &observations)
        if UserDefaults.standard.bool(forKey: "panelHiddenByUser") { automaticBinding.hide() }
        model.tracker.onChange = { [weak self] in
            self?.followFocusedSession()
            self?.update()
        }
        model.tracker.onGeometry = { [weak self] id, frame in
            guard let self, self.automaticBinding.isShown, !self.dragging, !self.model.standalonePanel,
                self.attachedWindow?.id == id, self.panel.isVisible,
                !self.model.tracker.hidden, self.model.tracker.foreground
            else { return }
            self.position(beside: frame)
        }
        model.store.objectWillChange.sink { [weak self] in DispatchQueue.main.async { self?.update() } }.store(
            in: &observations)
        model.simulators.objectWillChange.sink { [weak self] in DispatchQueue.main.async { self?.update() } }.store(
            in: &observations)
        model.manager.objectWillChange.sink { [weak self] in DispatchQueue.main.async { self?.update() } }.store(
            in: &observations)
        model.$freePanel.sink { [weak self] _ in DispatchQueue.main.async { self?.update() } }.store(in: &observations)
        model.$panelSide.sink { [weak self] _ in DispatchQueue.main.async { self?.update() } }.store(in: &observations)
        // Re-evaluate after AppKit finishes activating, closing or minimizing settings.
        for name in [
            NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
            NSWindow.willCloseNotification,
        ] {
            NotificationCenter.default.publisher(for: name).sink { [weak self] _ in
                DispatchQueue.main.async { self?.update() }
            }.store(in: &observations)
        }
        model.bindWindow = { [weak self] id in
            guard let self else { return }
            self.model.panelWindowBindings[self.bindingKey] = id
            self.model.freePanel = false
            self.show()
        }
        model.resetPanel = { [weak self] in
            guard let self else { return }
            self.model.panelWindowBindings.removeValue(forKey: self.bindingKey)
            UserDefaults.standard.removeObject(forKey: "panelOffsetX")
            UserDefaults.standard.removeObject(forKey: "panelOffsetY")
            self.model.freePanel = false
            self.show()
        }
        update()
    }
    private func followFocusedSession() {
        let tracker = model.tracker
        let hostActive = SimulatorHost.bundleIDs.contains(
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
        let focus = hostActive ? tracker.focusedWindowID : nil
        guard focus != lastFocusedSimulator else { return }
        lastFocusedSimulator = focus
        guard let focus, automaticBinding.isShown, !dragging, !model.standalonePanel, model.manualPanelWindowID == nil,
            let window = tracker.windows.first(where: { $0.id == focus && !$0.minimized && !$0.hidden })
        else { return }
        model.followSession(windowTitle: window.title)
    }
    private var bindingKey: String { model.panelBindingKey }
    func avoidCoveringSettings(_ window: NSWindow) {
        settingsWindow = window
        update()
    }
    private var boundWindow: SimulatorWindow? {
        guard !model.standalonePanel, model.tracker.trusted else { return nil }
        let tracker = model.tracker
        let explicit = model.manualPanelWindowID.flatMap { id in tracker.windows.first { $0.id == id } }
        let automatic = automaticBinding.windowID.flatMap { id in tracker.windows.first { $0.id == id } }
        let matches = tracker.matching(model.selectedDevice, knownDevices: model.simulators.devices)
        if model.selectedDevice != nil || model.store.selected?.deviceID != nil {
            return explicit ?? (matches.count == 1 ? matches.first : nil)
        }
        return explicit ?? automatic ?? (matches.count == 1 ? matches.first : nil)
    }
    private func hide(persist: Bool = true) {
        automaticBinding.hide()
        if persist { UserDefaults.standard.set(true, forKey: "panelHiddenByUser") }
        statusButton = nil
        panel.orderOut(nil)
    }
    func show(from button: NSStatusBarButton? = nil) {
        if button != nil, model.togglePanelFromTray, panel.isVisible {
            hide()
            return
        }
        automaticBinding.show()
        UserDefaults.standard.removeObject(forKey: "panelHiddenByUser")
        statusButton = nil
        model.tracker.refresh()
        let tracker = model.tracker
        if let window = boundWindow {
            tracker.reveal(window)
            tracker.refresh()
        } else if let button {
            statusButton = button
            attachedWindow = nil
        }
        allowWithoutSimulator = boundWindow == nil
        update()
        panel.bringToFront()
    }
    func update() {
        let tracker = model.tracker
        if !dragging, boundWindow == nil {
            model.actualPanelSide = nil
            model.panelWidth = 344
        }
        if !dragging, panel.frame.height != model.panelHeight || panel.frame.width != model.panelWidth {
            var frame = panel.frame
            frame.origin.y = frame.maxY - model.panelHeight
            frame.size.height = model.panelHeight
            frame.size.width = model.panelWidth
            positioning = true
            panel.setFrame(frame, display: true)
            positioning = false
        }
        if lastTargetID != bindingKey {
            lastTargetID = bindingKey
            attachedWindow = nil
            // Keep Run reachable when the user selects a shutdown simulator.
            allowWithoutSimulator = panel.isVisible && boundWindow == nil
        }
        let deviceWindows = tracker.windows.filter { window in
            model.simulators.devices.contains { SimulatorWindowIdentity.matches(title: window.title, device: $0) }
        }
        let openedWindow = automaticBinding.update(
            windowIDs: deviceWindows.map(\.id), focusedID: tracker.focusedWindowID, autoShow: !model.standalonePanel)
        if openedWindow { statusButton = nil }
        guard automaticBinding.isShown else {
            panel.orderOut(nil)
            return
        }
        if let settingsWindow, NSApp.isActive,
            ControlPanel.settingsOwnFocus(settingsWindow, keyWindow: NSApp.keyWindow)
        {
            // Temporary visibility only: preserve the user's panel and binding state.
            panel.orderOut(nil)
            return
        }
        let window = boundWindow
        if window == nil, let button = statusButton, let buttonWindow = button.window {
            guard !dragging else { return }
            attachedWindow = nil
            model.attachmentStatus =
                model.standalonePanel
                ? (model.standaloneTarget ? L10n.text("Device • detached from Simulator") : L10n.text("Free Position"))
                : (tracker.trusted
                    ? L10n.text("Select a Simulator window in the settings menu")
                    : L10n.text("macOS has not granted Accessibility access to this copy of SimFlutDock"))
            let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
            let visible = buttonWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? anchor
            let origin = CGPoint(
                x: max(visible.minX, min(anchor.midX - panel.frame.width / 2, visible.maxX - panel.frame.width)),
                y: max(visible.minY, min(anchor.minY - panel.frame.height - 8, visible.maxY - panel.frame.height)))
            positioning = true
            panel.setFrameOrigin(origin)
            positioning = false
            panel.showIfNeeded()
            return
        }
        statusButton = nil
        if model.standalonePanel {
            guard !dragging else { return }
            attachedWindow = nil
            model.attachmentStatus =
                model.standaloneTarget ? L10n.text("Device • detached from Simulator") : L10n.text("Free Position")
            panel.showIfNeeded()
            return
        }
        if window != nil { allowWithoutSimulator = false }
        guard
            tracker.running
                ? ((!tracker.hidden && tracker.foreground) || (window == nil && allowWithoutSimulator))
                : allowWithoutSimulator
        else {
            if panel.isVisible, ProcessInfo.processInfo.arguments.contains("--verify-panel-follow") {
                NSLog(
                    "SimFlutDock follow: panel hidden with host, hidden=%d foreground=%d", tracker.hidden,
                    tracker.foreground)
            }
            panel.orderOut(nil)
            return
        }
        guard !dragging else { return }
        let matches = tracker.matching(model.selectedDevice, knownDevices: model.simulators.devices)
        if model.freePanel || !tracker.trusted {
            attachedWindow = nil
            model.attachmentStatus =
                tracker.trusted
                ? L10n.text("Free Position")
                : L10n.text("macOS has not granted Accessibility access to this copy of SimFlutDock")
            panel.showIfNeeded()
            return
        }
        guard let window else {
            if attachedWindow != nil {
                panel.orderOut(nil)
                return
            }
            attachedWindow = nil
            model.attachmentStatus =
                matches.count > 1
                ? L10n.text("Select a Simulator window in the settings menu")
                : L10n.text("Device window not found • select a window in the settings menu")
            // Unbound panel stays usable but never silently follows the wrong device.
            panel.showIfNeeded()
            return
        }
        guard !window.minimized && !window.hidden else {
            panel.orderOut(nil)
            return
        }
        if model.attachmentStatus != window.title { model.attachmentStatus = window.title }
        attachedWindow = window
        position(beside: tracker.currentFrame(of: window))
        panel.showIfNeeded()
    }
    private func position(beside windowFrame: CGRect) {
        let screen =
            NSScreen.screens.max { intersectionArea($0.frame, windowFrame) < intersectionArea($1.frame, windowFrame) }
            ?? NSScreen.main
        let visible = screen?.visibleFrame ?? windowFrame
        var size = PanelPlacement.attachedSize(window: windowFrame, visible: visible)
        size.height = model.horizontalPanelHeight
        let layout = PanelPlacement.attachedLayout(
            window: windowFrame, horizontalSize: size,
            verticalSize: CGSize(width: 50, height: PanelMetrics.verticalHeight),
            visible: visible, side: model.panelSide)
        model.actualPanelSide = layout.side
        if model.panelWidth != layout.frame.width { model.panelWidth = layout.frame.width }
        let frame = layout.frame
        guard panel.frame != frame else { return }
        positionedOrigin = frame.origin
        positioning = true
        panel.setFrame(frame, display: true)
        positioning = false
        if ProcessInfo.processInfo.arguments.contains("--verify-panel-follow") {
            NSLog(
                "SimFlutDock follow: simulator=%@ panel=%@ screen=%@ visible=%@ screens=%@",
                NSStringFromRect(windowFrame), NSStringFromRect(panel.frame), NSStringFromRect(screen?.frame ?? .zero),
                NSStringFromRect(visible),
                NSScreen.screens.map { "\(NSStringFromRect($0.frame)) visible=\(NSStringFromRect($0.visibleFrame))" }
                    .joined(separator: "; "))
        }
    }
    private func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let rect = a.intersection(b)
        return rect.isNull ? 0 : rect.width * rect.height
    }
    private func drag(with event: NSEvent) {
        statusButton = nil
        dragAnchor =
            !model.standalonePanel
            ? attachedWindow.map { ($0, model.tracker.currentFrame(of: $0).origin, panel.frame.origin) } : nil
        dragging = true
        panel.performDrag(with: event)
        dragging = false
        dragAnchor = nil
        model.tracker.refresh()
        update()
    }
    func windowDidMove(_ notification: Notification) {
        guard !positioning, panel.frame.origin != positionedOrigin else { return }
        positionedOrigin = nil
        if let anchor = dragAnchor {
            let origin = CGPoint(
                x: anchor.windowOrigin.x + panel.frame.minX - anchor.panelOrigin.x,
                y: anchor.windowOrigin.y + panel.frame.minY - anchor.panelOrigin.y)
            model.tracker.move(anchor.window, to: origin)
        } else {
            UserDefaults.standard.set(panel.frame.minX, forKey: "freePanelX")
            UserDefaults.standard.set(panel.frame.minY, forKey: "freePanelY")
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hide()
        return false
    }
}
