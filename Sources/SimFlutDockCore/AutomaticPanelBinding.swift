import Foundation

/// Keeps attachment tied to windows that actually appeared, independently of a project's saved device.
public struct AutomaticPanelBinding {
    public private(set) var windowID: UUID?
    private var knownIDs: Set<UUID> = []
    private enum Visibility { case waiting, shown, hidden }
    private var visibility = Visibility.waiting
    public var isShown: Bool { visibility == .shown }
    public init() {}

    public mutating func hide() {
        visibility = .hidden
    }

    public mutating func show() {
        visibility = .shown
    }

    /// A window identifies a device, but cannot distinguish apps sharing that device.
    public static func session(
        for title: String, devices: [SimulatorDevice], active: [SessionKey]
    ) -> SessionKey? {
        let matches = devices.filter {
            SimulatorWindowIdentity.matches(title: title, device: $0, knownDevices: devices)
        }
        guard matches.count == 1, let device = matches.first else { return nil }
        let sessions = active.filter { $0.deviceID == device.id }
        return sessions.count == 1 ? sessions.first : nil
    }

    /// Returns true when a newly discovered window should reopen the panel.
    @discardableResult public mutating func update(
        windowIDs: [UUID], focusedID: UUID?, autoShow: Bool = true
    ) -> Bool {
        let current = Set(windowIDs)
        let newIDs = current.subtracting(knownIDs)
        knownIDs = current
        let previous = windowID
        let focused = focusedID.flatMap { current.contains($0) ? $0 : nil }
        if let focused, newIDs.contains(focused) {
            windowID = focused
        } else if newIDs.count == 1 {
            windowID = newIDs.first
        } else if let focused {
            windowID = focused
        } else if let previous, current.contains(previous) {
            windowID = previous
        } else {
            windowID = current.count == 1 ? current.first : nil
        }
        guard let windowID, autoShow, visibility != .hidden,
            newIDs.contains(windowID) || previous == nil
        else { return false }
        show()
        return true
    }
}
