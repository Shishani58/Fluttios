import AppKit
import Combine
import SwiftUI

// Standalone AppKit regression harness: no project data or Simulator actions.
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let frame = NSRect(x: -10000, y: -10000, width: 50, height: 374)
func window() -> NSWindow {
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    return window
}
let settings = window()
let panel = ControlPanel(
    contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
panel.isReleasedWhenClosed = false
panel.isFloatingPanel = false
panel.hidesOnDeactivate = false
panel.observeMenus()
let popover = window()
let sheet = window()
defer {
    panel.removeChildWindow(popover)
    settings.removeChildWindow(sheet)
    for window in [settings, panel, popover, sheet] { window.orderOut(nil) }
}
var checks = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), message)
    checks += 1
}

let vertical = PanelMetrics(width: 50, vertical: true)
check(vertical.project == vertical.icon && vertical.run == vertical.icon, "Side panels must stay compact")
let compact = PanelMetrics(width: 344, vertical: false)
let wide = PanelMetrics(width: 576, vertical: false)
check(wide.run > compact.run && wide.project > compact.project, "Extra space must reach the launch and project buttons")
check(wide.logs > compact.logs && wide.devTools > compact.devTools, "Wide panels must expand tool buttons")
check(8 * PanelMetrics.controlHeight + 4 * vertical.spacing + 48 + 2 * PanelMetrics.inset <= PanelMetrics.verticalHeight,
      "Side panels must fit the hide button and both drag handles")
for width in 248...1200 {
    let metrics = PanelMetrics(width: CGFloat(width), vertical: false)
    let controls = metrics.project + metrics.run + metrics.stop + metrics.logs + metrics.devTools + 3 * metrics.icon
    let gaps = 4 * metrics.spacing + 2 * PanelMetrics.inset + 2 * (2 * PanelMetrics.dragWidth + 1)
    check(controls + gaps <= CGFloat(width), "Controls must leave room for both drag handles at width \(width)")
}

settings.orderFront(nil)
check(ControlPanel.settingsOwnFocus(settings, keyWindow: settings), "Focused settings must hide the panel")
check(!ControlPanel.settingsOwnFocus(settings, keyWindow: panel), "Panel focus must not hide the panel")
check(!ControlPanel.settingsOwnFocus(settings, keyWindow: nil), "Focus handoff must not hide the panel")
panel.addChildWindow(popover, ordered: .above)
check(!ControlPanel.settingsOwnFocus(settings, keyWindow: popover), "Panel popover must not be mistaken for settings")
settings.addChildWindow(sheet, ordered: .above)
check(ControlPanel.settingsOwnFocus(settings, keyWindow: sheet), "Settings child dialogs must hide the panel")
settings.orderOut(nil)
check(!ControlPanel.settingsOwnFocus(settings, keyWindow: settings), "Closed settings must not suppress the panel")
check(
    !ControlPanel.settingsOwnFocus(settings, keyWindow: sheet),
    "Hidden settings descendants must not suppress the panel")
panel.showIfNeeded()
check(panel.isVisible, "Hidden panel must reopen")
let number = panel.windowNumber
for _ in 0..<20 { panel.showIfNeeded() }
check(
    panel.isVisible && panel.windowNumber == number && popover.parent === panel,
    "Refresh must preserve the panel and its popover")
panel.orderOut(nil)
panel.showIfNeeded()
check(panel.isVisible, "Panel must reopen after explicit hiding")

// Explicit presentation must not leave the panel at a floating window level.
panel.bringToFront()
check(panel.level == .normal && !panel.isFloatingPanel, "Tray presentation must use ordinary window ordering")
for _ in 0..<20 { panel.showIfNeeded() }
check(panel.level == .normal, "Background refresh must preserve the ordinary window level")
panel.orderOut(nil)
panel.bringToFront()
check(panel.isVisible && panel.level == .normal, "Explicit presentation must reopen the panel without pinning it")

final class TrackedMenu: NSMenu {
    var cancellations = 0
    override func cancelTrackingWithoutAnimation() {
        cancellations += 1
        super.cancelTrackingWithoutAnimation()
    }
}
let menu = TrackedMenu(title: "Panel position")
let submenu = TrackedMenu(title: "Attach to Simulator")
let center = NotificationCenter.default
center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
center.post(name: NSMenu.didBeginTrackingNotification, object: submenu)
panel.orderOut(nil)
check(menu.cancellations == 1 && submenu.cancellations == 1, "Hiding the panel must dismiss every tracked submenu")
panel.showIfNeeded()
center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
center.post(name: NSMenu.didEndTrackingNotification, object: menu)
panel.orderOut(nil)
check(menu.cancellations == 1, "Already closed menus must be released from tracking")
panel.showIfNeeded()
center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
if let otherApp = NSWorkspace.shared.runningApplications.first(where: {
    $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
}) {
    NSWorkspace.shared.notificationCenter.post(
        name: NSWorkspace.didActivateApplicationNotification, object: NSWorkspace.shared,
        userInfo: [NSWorkspace.applicationUserInfoKey: otherApp])
    check(menu.cancellations == 2, "Switching to another application must dismiss panel menus")
}
// A utility panel can accept a mouse click without taking keyboard focus.
let outside = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
outside.becomesKeyOnlyIfNeeded = true
outside.setFrameOrigin(NSPoint(x: frame.minX - 200, y: frame.minY))
outside.orderFront(nil)
let projects = ProjectsPopover()
let content = NSViewController()
content.view = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 60))
projects.contentViewController = content
func click(_ window: NSWindow, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        app.sendEvent(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: 20, y: 20), modifierFlags: [],
            timestamp: time, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
    }
}
for _ in 0..<2 {
    let earlierClick = ProcessInfo.processInfo.systemUptime - 0.1
    projects.show(from: panel.contentView!)
    check(projects.isShown, "Projects must open")
    check(content.view.window?.alphaValue == 1 && content.view.window?.ignoresMouseEvents == false,
          "The project window must accept input from the first frame")
    click(outside, at: earlierClick)
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
    check(projects.isShown, "An event from before opening must not close Projects")
    click(content.view.window!)
    check(projects.isShown, "Clicking inside Projects must keep it open")
    let picker = window()
    content.view.window!.addChildWindow(picker, ordered: .above)
    click(picker)
    check(projects.isShown, "Interacting with a nested picker must keep Projects open")
    content.view.window!.removeChildWindow(picker)
    picker.orderOut(nil)
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        click(outside)
        if projects.isShown {
            projects.toggleWhileShown()
        } else {
            projects.show(from: panel.contentView!)
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.25))
        check(projects.isShown && content.view.window?.ignoresMouseEvents == false,
              "Reopening during fade must cancel the old close and accept clicks")
    }
    click(outside)
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
    check(!projects.isShown, "Clicking a panel that does not take focus must dismiss Projects")
}
// A menu-bar click can arrive through a different window before the
// status button's mouse-up action. Only the button should toggle Projects.
let menuBar = window()
menuBar.setFrame(panel.frame, display: false)
menuBar.orderFront(nil)
projects.show(from: panel.contentView!)
click(menuBar)
if projects.isShown {
    projects.toggleWhileShown()
} else {
    projects.show(from: panel.contentView!)
}
RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.25))
check(!projects.isShown, "A second click on the tray icon must close Projects exactly once")
menuBar.orderOut(nil)
outside.orderOut(nil)

final class DeviceSelection: ObservableObject {
    @Published var open = false
}
struct DeviceButton: View {
    @ObservedObject var selection: DeviceSelection
    var body: some View {
        Button("Devices") { selection.open.toggle() }
            .devicePopover(isPresented: $selection.open) { Text("Picker").frame(width: 150, height: 80) }
    }
}
let selection = DeviceSelection()
let host = window()
host.contentView = NSHostingView(rootView: DeviceButton(selection: selection))
host.orderFront(nil)
var picker: NSPopover?
let observer = center.addObserver(forName: NSPopover.didShowNotification, object: nil, queue: nil) { note in
    picker = note.object as? NSPopover
}
defer { center.removeObserver(observer); picker?.close(); host.orderOut(nil) }
for _ in 0..<3 {
    selection.open = true
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))
    check(picker?.isShown == true, "The device picker must reopen immediately after choosing a device")
    selection.open = false
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))
    check(picker?.isShown == false, "Closing must finish before the next device click")
}
print("Panel presentation: \(checks) checks passed")
