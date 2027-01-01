import AppKit
import OSLog
import SimFlutDockCore
import SwiftUI

private let pickerLog = Logger(subsystem: "com.fluttios.app", category: "DevicePicker")

// SwiftUI's popover dismissal can start a window transaction during a Core Animation
// commit. Let AppKit own the picker window and keep its SwiftUI content in sync.
private struct DevicePopover<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    @Environment(\.isEnabled) private var enabled
    let controlsVisible: Bool
    let content: Content

    final class Coordinator: NSObject, NSPopoverDelegate {
        let popover = NSPopover()
        var binding: Binding<Bool>
        weak var anchor: NSView?
        var clickMonitor: Any?
        var controlsVisible = true
        var enabled = true
        private let traceID = String(UUID().uuidString.prefix(8))

        func log(_ action: String) {
            let visible = popover.contentViewController?.view.window?.isVisible == true
            let attached = anchor?.window != nil
            pickerLog.notice("id=\(self.traceID, privacy: .public) action=\(action, privacy: .public) requested=\(self.binding.wrappedValue) shown=\(self.popover.isShown) visible=\(visible) controls=\(self.controlsVisible) enabled=\(self.enabled) attached=\(attached)")
        }

        init(binding: Binding<Bool>) {
            self.binding = binding
            super.init()
            popover.behavior = .transient
            // While the close animation runs, isShown stays true after the window disappears.
            // Finish closing before another click can reopen the picker.
            popover.animates = false
            popover.delegate = self
        }

        func popoverShouldClose(_ popover: NSPopover) -> Bool {
            // Leave a click on the anchor to the SwiftUI button's toggle action.
            guard let anchor, let event = NSApp.currentEvent, event.window === anchor.window,
                event.type == .leftMouseDown || event.type == .leftMouseUp
            else { return true }
            return !anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil))
        }

        func popoverDidClose(_ notification: Notification) {
            log("didClose")
            binding.wrappedValue = false
            popover.contentViewController = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(binding: $isPresented) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.anchor = view
        // Observe the click even when SwiftUI does not deliver it to the button.
        coordinator.clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) {
            [weak view, weak coordinator] event in
            if let view, let window = view.window, event.window === window,
                view.bounds.contains(view.convert(event.locationInWindow, from: nil))
            {
                coordinator?.log(event.type == .leftMouseDown ? "mouseDown" : "mouseUp")
            }
            return event
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.binding = $isPresented
        coordinator.controlsVisible = controlsVisible
        coordinator.enabled = enabled
        let popover = coordinator.popover
        if let host = popover.contentViewController as? NSHostingController<Content> {
            host.rootView = content
        }
        guard isPresented != popover.isShown else {
            if isPresented && popover.contentViewController?.view.window?.isVisible != true {
                coordinator.log("shownButHidden")
            }
            return
        }
        coordinator.log(isPresented ? "requestOpen" : "requestClose")
        DispatchQueue.main.async {
            guard coordinator.binding.wrappedValue != popover.isShown else {
                coordinator.log("requestSuperseded")
                return
            }
            if coordinator.binding.wrappedValue {
                guard view.window != nil else {
                    coordinator.log("missingWindow")
                    return
                }
                let host = NSHostingController(rootView: content)
                host.view.setFrameSize(host.view.fittingSize)
                popover.contentViewController = host
                popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
                coordinator.log("afterShow")
            } else {
                popover.close()
                coordinator.log("afterClose")
            }
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.clickMonitor { NSEvent.removeMonitor(monitor) }
        coordinator.clickMonitor = nil
        if coordinator.popover.isShown { coordinator.log("removed") }
        coordinator.popover.delegate = nil
        coordinator.popover.close()
    }
}

extension View {
    func devicePopover<Content: View>(
        isPresented: Binding<Bool>, controlsVisible: Bool = true, @ViewBuilder content: () -> Content
    ) -> some View {
        background(DevicePopover(isPresented: isPresented, controlsVisible: controlsVisible, content: content())
            .allowsHitTesting(false))
    }
}

struct DeviceMenu: View {
    @ObservedObject var model: AppModel
    @State private var showingPicker = false

    private var selection: String {
        let device =
            model.selectedDevice?.name
            ?? L10n.text(model.store.selected?.deviceID != nil ? "Unavailable" : "Automatic")
        return "\(model.launchMode.title) · \(device)"
    }

    var body: some View {
        Button {
            showingPicker.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: model.selectedDevice?.symbol ?? "iphone")
                    .frame(width: 14).accessibilityHidden(true)
                Text(selection).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
            }.frame(maxWidth: 300, alignment: .leading)
        }
        .buttonStyle(.plain)
        .devicePopover(isPresented: $showingPicker) {
            DevicePicker(model: model) { showingPicker = false }
        }
        .help(L10n.text("Select device and launch mode"))
        .accessibilityLabel(L10n.text("Device and launch mode"))
        .accessibilityValue(selection)
    }
}

extension SimulatorDevice {
    fileprivate var runtimeTitle: String {
        let runtime = self.runtime ?? targetPlatform
        // simctl runtime identifiers arrive as “iOS 26 5”.
        if isIOSSimulator, runtime.hasPrefix("iOS ") {
            return "iOS " + runtime.dropFirst(4).replacingOccurrences(of: " ", with: ".")
        }
        return runtime == "ios" ? "iOS" : runtime
    }

    fileprivate func matches(_ search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || "\(name) \(runtimeTitle)".localizedCaseInsensitiveContains(query)
    }
}

struct DevicePicker: View {
    @ObservedObject var model: AppModel
    var project: Project? = nil
    let close: () -> Void
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @AppStorage("devicePicker.otherDevicesExpanded") private var otherDevicesExpanded = true
    @AppStorage("devicePicker.simulatorsExpanded") private var simulatorsExpanded = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var canSelectDevice: Bool {
        model.store.selected != nil && !model.simulatorToolBusy && !model.manager.shuttingDown
    }
    private var activeSessions: [FlutterSession] {
        guard let project else { return [] }
        return model.manager.deviceSessions(for: project.id).filter(\.hasWork)
    }
    private var devices: [SimulatorDevice] {
        let active = Set(activeSessions.compactMap { $0.device?.id })
        return model.simulators.devices.filter {
            !active.contains($0.id) && $0.matches(search)
        }.sorted {
            if ($0.state == "Booted") != ($1.state == "Booted") { return $0.state == "Booted" }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    var body: some View {
        let visibleDevices = devices
        let sessions = activeSessions.filter { session in session.device?.matches(search) == true }
        VStack(alignment: .leading, spacing: 0) {
            searchBar
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if let project, !sessions.isEmpty {
                        HStack {
                            Text(L10n.text("Active sessions")).font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(L10n.text("Reload all")) { model.reloadAll(project) }
                                .controlSize(.small)
                                .disabled(model.reloadTargets(for: project).isEmpty)
                        }.padding(.horizontal, 10).padding(.bottom, 4)
                        ForEach(sessions) { session in
                            if let device = session.device {
                                deviceRow(device, session: session)
                            }
                        }
                    }
                    ForEach(0..<3, id: \.self) { section in
                        let group = visibleDevices.filter { device in
                            let pinned = model.pinnedSimulatorIDs.contains(device.id)
                            switch section {
                            case 0: return device.isIOSSimulator && pinned
                            case 1: return !device.isIOSSimulator
                            default: return device.isIOSSimulator && !pinned
                            }
                        }
                        if !group.isEmpty {
                            sectionHeader(section, count: group.count)
                            if isExpanded(section) {
                                ForEach(group) { device in
                                    deviceRow(device)
                                }
                            }
                        }
                    }
                    if visibleDevices.isEmpty && sessions.isEmpty {
                        VStack(spacing: 6) {
                            Text(
                                model.simulators.refreshing
                                    ? L10n.text("Searching for devices…")
                                    : (search.isEmpty ? L10n.text("No devices found") : L10n.text("No matches"))
                            ).fontWeight(.medium)
                            Text(
                                model.simulators.refreshing
                                    ? L10n.text("Getting the list from Xcode and Flutter.")
                                    : (search.isEmpty
                                        ? L10n.text("Refresh the list and check the connection.")
                                        : L10n.text("Try another name or OS version."))
                            )
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity).padding(.vertical, 32)
                    }
                }
                .padding(.horizontal, 8).padding(.bottom, 8)
            }
            .frame(height: project == nil ? 420 : nil)

            Divider()
            launchControls
        }
        .frame(width: project == nil ? 460 : nil)
        .task {
            if project == nil { searchFocused = true }
            await model.refreshDevices()
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(L10n.text("Search devices or OS versions"), text: $search)
                    .textFieldStyle(.plain).focused($searchFocused)
                if !search.isEmpty {
                    Button {
                        search = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 30, height: 30)
                    }
                    .foregroundStyle(.secondary).accessibilityLabel(L10n.text("Clear search"))
                }
            }
            .padding(.leading, 10).padding(.trailing, 4)
            .frame(height: 32)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8).strokeBorder(
                    searchFocused ? Color.accentColor : Color.primary.opacity(0.08)))
            action(
                "arrow.clockwise", title: L10n.text(model.simulators.refreshing ? "Refreshing…" : "Refresh"),
                loading: model.simulators.refreshing
            ) {
                Task { await model.refreshDevices() }
            }
            if project == nil {
                action("xmark", title: L10n.text("Close device picker"), perform: close)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var launchControls: some View {
        let automatic = model.store.selected?.deviceID == nil
        return VStack(alignment: .leading, spacing: 0) {
            if let error = model.simulatorBootError {
                notice(error, symbol: "exclamationmark.triangle")
            }
            if model.simulators.error != nil {
                Button {
                    model.message = model.simulators.error
                } label: {
                    Label(L10n.text("Device discovery error"), systemImage: "exclamationmark.triangle")
                }.foregroundStyle(.orange).controlSize(.small).padding(.bottom, 8)
            }
            if let session = model.selectedSession, session.hasWork,
                session.launchProject?.launch.mode != model.launchMode
            {
                notice(L10n.text("To apply the selected mode, press Rerun."), symbol: "info.circle")
            }
            HStack(spacing: 14) {
                Button {
                    model.chooseDevice(nil)
                } label: {
                    Label(L10n.text("Automatic"), systemImage: automatic ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(automatic ? Color.accentColor : Color.secondary)
                        .font(.system(size: 12, weight: .medium))
                        .frame(minHeight: 30).contentShape(Rectangle())
                }
                .disabled(!canSelectDevice || model.checkingLaunchDevice)
                .help(L10n.text("Prefer a running iOS simulator, otherwise start an available one"))
                .accessibilityValue(L10n.text(automatic ? "Selected" : "Not selected"))
                HStack(spacing: 2) {
                    ForEach(LaunchMode.allCases, id: \.self) { mode in
                        let selected = model.launchMode == mode
                        Button {
                            model.chooseLaunchMode(mode)
                        } label: {
                            Text(mode.title)
                                .font(.system(size: 12, weight: .medium))
                                .frame(maxWidth: .infinity, minHeight: 30)
                                .background {
                                    RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor))
                                        .opacity(selected ? 1 : 0)
                                        .animation(feedback, value: selected)
                                }
                                .contentShape(Rectangle())
                        }
                        .disabled(
                            !canSelectDevice || !mode.supports(model.selectedDevice) || model.checkingLaunchDevice
                        )
                        .accessibilityValue(L10n.text(selected ? "Selected" : "Not selected"))
                    }
                }
                .padding(2).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel(L10n.text("Launch Mode"))
            }.buttonStyle(.plain)
        }.padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var feedback: Animation? {
        reduceMotion ? nil : PanelMetrics.feedback
    }

    private func action(
        _ symbol: String, title: String, tint: Color = .secondary, loading: Bool = false,
        perform: @escaping () -> Void
    ) -> some View {
        Button(action: perform) {
            Group {
                if loading {
                    ProgressView().controlSize(.small).environment(\.isEnabled, true)
                } else {
                    Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(tint)
                }
            }
            .frame(width: 30, height: 30)
            .modifier(PanelControlSurface())
        }
        .buttonStyle(.plain).disabled(loading).help(title).accessibilityLabel(title)
    }

    private func deviceRow(_ device: SimulatorDevice, session: FlutterSession? = nil) -> some View {
        let selected = model.store.selected?.deviceID == device.id
        let booting = model.bootingSimulatorIDs.contains(device.id)
        let active = session?.hasWork == true || device.state == "Booted"
        let status = booting ? L10n.text("Starting…") : statusTitle(device)
        let runtime = device.runtimeTitle
        let key = project.map { SessionKey(projectID: $0.id, deviceID: device.id) }
        let busy =
            key.map { model.manager.rerunningIDs.contains($0) || model.manager.foregroundIDs.contains($0) } ?? false
        let checking = selected && model.checkingLaunchDevice
        return HStack(spacing: 3) {
            Button {
                model.chooseDevice(device)
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: selected ? "checkmark.circle.fill" : device.symbol)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        .frame(width: 20).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name).font(.system(size: 13, weight: selected ? .semibold : .medium))
                            .lineLimit(1).truncationMode(.middle)
                        HStack(spacing: 5) {
                            if active {
                                Circle().fill(session?.state.isBusy == true ? Color.orange : Color.green).frame(
                                    width: 6, height: 6
                                ).accessibilityHidden(true)
                            }
                            if let session {
                                Text(
                                    "\(session.launchProject?.launch.mode.title ?? model.launchMode.title) · \(session.progressMessage ?? session.state.title)"
                                )
                            } else {
                                Text("\(runtime) · \(status)")
                            }
                        }.font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if let error = session?.error {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                            .help(error).accessibilityLabel(error)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!canSelectDevice || model.checkingLaunchDevice)
            .help("\(device.name) · \(runtime) · \(session?.state.title ?? status)")
            .accessibilityValue(L10n.text(selected ? "Selected" : "Not selected"))

            if let session {
                if let project, device.isIOSSimulator, session.state == .running {
                    action("macwindow", title: L10n.text("Show {0} on {1}", project.name, device.name)) {
                        close()
                        model.showRunningApp(project, on: device)
                    }.disabled(
                        busy || model.checkingLaunchDevice || model.simulatorToolBusy || model.manager.shuttingDown)
                }
                action("stop.fill", title: L10n.text("Stop on {0}", device.name), tint: .red) { session.stop() }
                    .disabled(!session.canStop || busy)
            }
            if device.isIOSSimulator {
                if session == nil && (booting || (device.isAvailable && device.state == "Shutdown")) {
                    action(
                        "power", title: L10n.text(booting ? "Starting {0}" : "Start simulator {0}", device.name),
                        loading: booting
                    ) { model.bootSimulator(device) }
                }
                let pinned = model.pinnedSimulatorIDs.contains(device.id)
                action(
                    pinned ? "pin.fill" : "pin", title: L10n.text(pinned ? "Unpin {0}" : "Pin {0}", device.name),
                    tint: pinned ? .accentColor : .secondary
                ) { model.toggleSimulatorPin(device) }
            }
            if let project {
                let title =
                    session == nil ? L10n.text("Run on {0}", device.name) : L10n.text("Smart Run") + " · " + device.name
                action(
                    session == nil ? "play.fill" : "arrow.clockwise", title: title, tint: .accentColor,
                    loading: checking || session?.state.isBusy == true
                ) {
                    model.smartRun(project, device: device)
                }
                .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
                .disabled(
                    booting || busy || !(session?.canRerun ?? device.isAvailable)
                        || model.checkingLaunchDevice || model.simulatorToolBusy || model.manager.shuttingDown)
            }
        }
        .padding(.horizontal, 8)
        .background {
            RoundedRectangle(cornerRadius: 9).fill(Color.accentColor)
                .opacity(selected ? 0.12 : 0).animation(feedback, value: selected)
        }
        .modifier(PanelControlSurface())
    }

    private func isExpanded(_ section: Int) -> Bool {
        if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        switch section {
        case 1: return otherDevicesExpanded
        case 2: return simulatorsExpanded
        default: return true
        }
    }

    @ViewBuilder
    private func sectionHeader(_ section: Int, count: Int) -> some View {
        let title =
            section == 0
            ? L10n.text("Pinned") : (section == 1 ? L10n.text("Other Devices") : L10n.text("iOS Simulators"))
        let expanded = isExpanded(section)
        if section == 0 || !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            HStack {
                Text(title)
                Spacer()
                Text("\(count)").monospacedDigit()
            }
            .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.leading, 10).padding(.trailing, 12).padding(.top, 10).padding(.bottom, 4)
        } else {
            Button {
                withAnimation(feedback) {
                    if section == 1 { otherDevicesExpanded.toggle() } else { simulatorsExpanded.toggle() }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .animation(
                            reduceMotion ? nil : .timingCurve(0.77, 0, 0.175, 1, duration: 0.18), value: expanded
                        )
                        .frame(width: 12).accessibilityHidden(true)
                    Text(title)
                    Spacer()
                    Text("\(count)").monospacedDigit()
                }
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.leading, 10).padding(.trailing, 12)
                .frame(maxWidth: .infinity, minHeight: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(expanded ? L10n.text("Expanded") : L10n.text("Collapsed"))
        }
    }

    private func notice(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol).font(.system(size: 11)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true).padding(.bottom, 10)
    }

    private func statusTitle(_ device: SimulatorDevice) -> String {
        switch device.state {
        case "Booted": return L10n.text("Running")
        case "Shutdown": return L10n.text("Shut down")
        case "Available": return L10n.text("Available")
        default: return device.state
        }
    }
}

struct TileDevicePicker: View {
    @ObservedObject var model: AppModel
    let project: Project
    let close: () -> Void
    @State private var search = ""
    @FocusState private var focused: Bool

    private var currentProject: Project {
        model.store.projects.first(where: { $0.id == project.id }) ?? project
    }

    private enum Section: String, CaseIterable {
        case pinned = "Pinned"
        case phones = "Phones"
        case simulators = "iOS Simulators"
        case other = "Other Devices"
    }

    private func section(for device: SimulatorDevice) -> Section {
        if device.isIOSSimulator {
            return model.pinnedSimulatorIDs.contains(device.id) ? .pinned : .simulators
        }
        return device.isPhysical ? .phones : .other
    }

    private func choose(_ device: SimulatorDevice?) {
        pickerLog.notice("action=chooseDevice")
        model.chooseDevice(device, for: currentProject)
        close()
    }

    var body: some View {
        let devices = model.simulators.devices.filter { $0.matches(search) }
        let groups = Dictionary(grouping: devices, by: section(for:))
        let rowsHeight = CGFloat(devices.count * 32 + groups.count * 24)
        VStack(spacing: 5) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(L10n.text("Search devices"), text: $search)
                    .textFieldStyle(.plain).focused($focused)
                    .onSubmit {
                        if devices.count == 1, let only = devices.first, only.isAvailable, !model.checkingLaunchDevice {
                            choose(only)
                        }
                    }
                if !search.isEmpty {
                    Button {
                        search = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .accessibilityLabel(L10n.text("Clear search"))
                }
            }
            .padding(.horizontal, 9).frame(height: 32)
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 3).padding(.top, 3)
            if devices.isEmpty {
                Text(
                    L10n.text(
                        model.simulators.refreshing
                            ? "Searching for devices…" : search.isEmpty ? "No devices found" : "No matches")
                )
                .foregroundStyle(.secondary).padding(.vertical, 12)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Section.allCases, id: \.self) { section in
                            if let group = groups[section] {
                                Text(L10n.text(section.rawValue)).font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary).padding(.horizontal, 9).frame(height: 24)
                                ForEach(group) { device in
                                    row(device)
                                }
                            }
                        }
                    }
                }.frame(height: min(264, rowsHeight))
            }
            Divider()
            if let error = model.simulatorBootError ?? model.simulators.error {
                Text(L10n.display(error)).font(.caption).lineLimit(2).help(error).foregroundStyle(.orange)
            }
            Button {
                choose(nil)
            } label: {
                HStack {
                    Label(L10n.text("Automatic"), systemImage: "sparkles")
                    Spacer()
                    if currentProject.deviceID == nil { Image(systemName: "checkmark") }
                }.padding(.horizontal, 9).frame(height: 28).modifier(PanelControlSurface())
            }
            .disabled(model.checkingLaunchDevice)
            .accessibilityValue(L10n.text(currentProject.deviceID == nil ? "Selected" : "Not selected"))
            Button {
                Task { await model.refreshDevices(for: currentProject) }
            } label: {
                HStack {
                    Label(
                        L10n.text(model.simulators.refreshing ? "Refreshing…" : "Refresh list"),
                        systemImage: "arrow.clockwise")
                    Spacer()
                    if model.simulators.refreshing { ProgressView().controlSize(.small) }
                }.padding(.horizontal, 9).frame(height: 28).modifier(PanelControlSurface())
            }.disabled(model.simulators.refreshing)
        }
        .buttonStyle(.plain)
        .padding(7).frame(width: 310)
        .background(.regularMaterial)
        .task {
            focused = true
            await model.refreshDevices(for: currentProject)
        }
    }

    private func row(_ device: SimulatorDevice) -> some View {
        let selected = currentProject.deviceID == device.id
        let booting = model.bootingSimulatorIDs.contains(device.id)
        let active =
            device.state == "Booted"
            || model.manager.sessions[SessionKey(projectID: project.id, deviceID: device.id)]?.hasWork == true
        return HStack(spacing: 0) {
            Button {
                choose(device)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: device.symbol).frame(width: 16).accessibilityHidden(true)
                    Text(device.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 3)
                    if active {
                        Circle().fill(.green).frame(width: 7, height: 7).accessibilityLabel(L10n.text("Running"))
                    }
                    if selected { Image(systemName: "checkmark").fontWeight(.semibold).accessibilityHidden(true) }
                }
                .padding(.horizontal, 9).frame(height: 32).contentShape(Rectangle())
            }
            .help("\(device.name) · \(device.runtimeTitle)")
            .accessibilityValue(L10n.text(selected ? "Selected" : "Not selected"))
            .disabled(!device.isAvailable || model.checkingLaunchDevice)
            if device.isIOSSimulator && device.isAvailable && (booting || device.state == "Shutdown") {
                Button {
                    model.bootSimulator(device)
                } label: {
                    Group {
                        if booting { ProgressView().controlSize(.small) } else { Image(systemName: "power") }
                    }.frame(width: 30, height: 30).modifier(PanelControlSurface())
                }
                .disabled(booting)
                .help(L10n.text("Start simulator {0}", device.name))
                .accessibilityLabel(L10n.text(booting ? "Starting {0}" : "Start simulator {0}", device.name))
            }
        }
        .background(Color.accentColor.opacity(selected ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 7))
        .modifier(PanelControlSurface())
    }
}
