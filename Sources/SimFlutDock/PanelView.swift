import AppKit
import SimFlutDockCore
import SwiftUI

struct SessionButtons: View {
    @ObservedObject var model: AppModel
    var panel: PanelMetrics?
    private var compact: Bool { panel != nil }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let panel {
                buttons.labelStyle(PanelLabelStyle()).buttonStyle(PanelButtonStyle(width: panel.stop))
            } else {
                buttons.buttonStyle(.bordered).controlSize(.small)
            }
        }
        .disabled(
            model.manager.shuttingDown
                || (model.selectedSessionKey.map {
                    model.manager.foregroundIDs.contains($0) || model.manager.rerunningIDs.contains($0)
                } ?? false))
    }
    @ViewBuilder
    private func sessionIcon(_ symbol: String, regular: String) -> some View {
        if compact {
            PanelIcon(symbol: symbol)
        } else {
            Image(systemName: regular)
        }
    }

    private var running: Bool { model.selectedSession?.hasWork == true }
    private var smartHelp: String {
        let action =
            running
            ? L10n.text("Smart Run — update the app, restarting or rebuilding if needed")
            : L10n.text("Run — start a new {0} session on the selected device", model.launchMode.title)
        guard let device = model.selectedDevice else { return action }
        return "\(action)\n\(device.name) · \(model.launchMode.title)"
    }

    private var smartButton: some View {
        Button {
            model.smartRun()
        } label: {
            Label {
                Text(L10n.text("Smart Run"))
            } icon: {
                if model.launchBusy {
                    if reduceMotion {
                        sessionIcon("hourglass", regular: "hourglass")
                    } else {
                        ProgressView().controlSize(.small).environment(\.isEnabled, true).frame(width: 18, height: 18)
                    }
                } else if running {
                    sessionIcon("arrow.clockwise", regular: "arrow.clockwise")
                } else {
                    sessionIcon("play.fill", regular: "play.fill")
                }
            }
            .foregroundStyle(Color.accentColor)
            .animation(reduceMotion ? nil : PanelMetrics.feedback, value: model.launchBusy)
            .frame(width: panel?.run, height: compact ? PanelMetrics.controlHeight : nil)
            .contentShape(Rectangle())
        }
        .disabled(!model.canRunOrRerun)
        .help(model.launchProgressMessage ?? smartHelp)
        .accessibilityLabel(L10n.text("Smart Run"))
        .accessibilityValue(model.launchProgressMessage ?? smartHelp)
    }

    private var manualMenu: some View {
        Menu {
            Button(L10n.text("Automatic")) { model.smartRun() }
                .disabled(!model.canRunOrRerun)
            Divider()
            Button(L10n.text("Hot Reload")) { model.restart(full: false) }
                .disabled(model.selectedSession?.canRestart != true)
                .help(L10n.text("Hot Reload — preserve Dart state"))
            Button(L10n.text("Hot Restart")) { model.restart(full: true) }
                .disabled(model.selectedSession?.canRestart != true)
                .help(L10n.text("Hot Restart — reset Dart state. After native code changes, use Rerun."))
            Button(L10n.text(running ? "Rerun" : "Run")) { model.run() }
                .disabled(!model.canRunOrRerun)
        } label: {
            if compact {
                Color.clear.contentShape(Rectangle())
            } else {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .accessibilityLabel(L10n.text("Launch actions"))
        .help(L10n.text("Launch actions"))
        .disabled(model.launchBusy)
    }

    private var buttons: some View {
        Group {
            if let panel {
                let vertical = model.verticalPanel
                let split = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
                split {
                    smartButton
                        .labelStyle(PanelLabelStyle(shortTitle: L10n.text("Launch")))
                        .buttonStyle(.plain)
                        .modifier(PanelControlSurface(active: model.canRunOrRerun))
                    Rectangle().fill(Color.accentColor.opacity(0.32))
                        .frame(width: vertical ? 18 : 1, height: vertical ? 1 : 18)
                        .accessibilityHidden(true)
                    manualMenu
                        .frame(
                            width: vertical ? panel.icon : panel.icon - 1,
                            height: vertical ? PanelMetrics.controlHeight - 1 : PanelMetrics.controlHeight
                        )
                        // Center in the entire segment, independent of the native menu's label insets.
                        .overlay {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .opacity(model.launchBusy ? 0.35 : 1)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        .modifier(PanelControlSurface(active: !model.launchBusy))
                }
                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            } else {
                HStack(spacing: 2) {
                    smartButton
                    manualMenu.fixedSize()
                }
            }
            Button {
                model.selectedSession?.stop()
            } label: {
                Label {
                    Text(L10n.text("Stop"))
                } icon: {
                    sessionIcon("stop.fill", regular: "stop.fill")
                }.foregroundStyle(model.selectedSession?.canStop == true ? Color.red : Color.primary)
            }
            .disabled(!(model.selectedSession?.canStop ?? false))
            .accessibilityLabel(L10n.text("Stop"))
            .help(L10n.text("Stop — stop only the selected session"))
        }
    }
}

struct PanelDragHandle: NSViewRepresentable {
    let model: AppModel
    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.drag = model.dragPanel
        return view
    }
    func updateNSView(_ view: DragView, context: Context) { view.drag = model.dragPanel }
    final class DragView: NSView {
        var drag: (NSEvent) -> Void = { _ in }
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) { drag(event) }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    }
}

struct PanelView: View {
    @ObservedObject var model: AppModel
    @State private var showingError = false
    @State private var showingDevTools = false
    private var hasError: Bool { model.message != nil || model.selectedSession?.error != nil }
    private var blockSeparator: some View {
        Group {
            if model.verticalPanel {
                VStack(spacing: 0) {
                    PanelDragHandle(model: model).frame(height: 11)
                    Rectangle().fill(Color.primary.opacity(0.14)).frame(width: 18, height: 1).accessibilityHidden(true)
                    PanelDragHandle(model: model).frame(height: 12)
                }.frame(width: PanelMetrics.controlSize, height: 24)
            } else {
                HStack(spacing: 0) {
                    PanelDragHandle(model: model).frame(minWidth: PanelMetrics.dragWidth, maxWidth: .infinity)
                    Rectangle().fill(Color.primary.opacity(0.14)).frame(width: 1, height: 18)
                        .accessibilityHidden(true)
                    PanelDragHandle(model: model).frame(minWidth: PanelMetrics.dragWidth, maxWidth: .infinity)
                }
                .frame(maxWidth: .infinity)
                .frame(height: PanelMetrics.rowHeight)
            }
        }
        .help(L10n.text("Drag the panel using the space between buttons"))
    }
    var body: some View {
        let metrics = PanelMetrics(width: model.panelWidth, vertical: model.verticalPanel)
        let layout = model.verticalPanel ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        let panelLayout =
            model.verticalPanel
            ? AnyLayout(VStackLayout(spacing: metrics.spacing))
            : AnyLayout(HStackLayout(spacing: metrics.spacing))
        layout {
            ProjectMenu(model: model)
                .environment(\.panelControlWidth, metrics.project)
            blockSeparator
            panelLayout {
                SessionButtons(model: model, panel: metrics)
            }
            blockSeparator
            panelLayout {
                Button {
                    model.showLogs()
                } label: {
                    Label {
                        Text(L10n.text("Logs"))
                    } icon: {
                        PanelIcon(symbol: "text.alignleft")
                    }
                }
                .labelStyle(PanelLabelStyle())
                .buttonStyle(PanelButtonStyle(width: metrics.logs))
                .accessibilityLabel(L10n.text("Show logs for the selected project"))
                .help(L10n.text("Show logs for the selected project"))
                Button {
                    showingDevTools.toggle()
                } label: {
                    Label {
                        Text("DevTools")
                    } icon: {
                        PanelIcon(symbol: "wrench.and.screwdriver")
                    }
                }
                .labelStyle(PanelLabelStyle())
                .buttonStyle(PanelButtonStyle(width: metrics.devTools))
                .accessibilityLabel("DevTools")
                .help(L10n.text("Open DevTools for the selected session"))
                .popover(isPresented: $showingDevTools, arrowEdge: .bottom) {
                    DevToolsPanel(model: model) { page in
                        showingDevTools = false
                        model.openDevTools(page: page)
                    }
                }
                Color.clear
                    .frame(width: metrics.icon, height: PanelMetrics.controlHeight)
                    .overlay {
                        Menu {
                            if hasError {
                                Button {
                                    showingError = true
                                } label: {
                                    Label(L10n.text("Show Error…"), systemImage: "exclamationmark.triangle")
                                }
                                Divider()
                            }
                            Button {
                                model.showSettings()
                            } label: {
                                Label(L10n.text("Settings…"), systemImage: "gearshape")
                            }
                            Menu {
                                Toggle(L10n.text("Free Position"), isOn: $model.freePanel)
                                Button(L10n.text("Reset Position")) { model.resetPanel() }
                                if !model.tracker.trusted {
                                    Button(L10n.text("Allow access in SimFlutDock settings")) {
                                        model.showSettings()
                                    }
                                } else if model.tracker.windows.isEmpty {
                                    Text(L10n.text("No open Simulator windows"))
                                } else {
                                    Menu(L10n.text("Attach to Simulator Window")) {
                                        ForEach(model.tracker.windows) { window in
                                            Button(
                                                "\(window.title) (\(Int(window.frame.minX)), \(Int(window.frame.minY)))"
                                            ) { model.bindWindow(window.id) }
                                        }
                                    }
                                }
                                Divider()
                                Button(L10n.text("Refresh Attachment")) { model.tracker.refresh() }
                            } label: {
                                Label(L10n.text("Panel Position"), systemImage: "rectangle.3.group")
                            }
                            Divider()
                            Button {
                                model.quitApp()
                            } label: {
                                Label(L10n.text("Quit SimFlutDock"), systemImage: "power")
                            }
                        } label: {
                            Color.clear.frame(width: 18, height: 18)
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    // Keep the icon outside the native menu's label and layout insets.
                    .overlay(alignment: .center) {
                        PanelIcon(symbol: hasError ? "exclamationmark.triangle.fill" : "gearshape")
                            .foregroundStyle(hasError ? Color.orange : Color.primary)
                            .allowsHitTesting(false)
                    }
                    .modifier(PanelControlSurface())
                    .accessibilityLabel(L10n.text("Panel settings and menu"))
                    .accessibilityValue(hasError ? L10n.text("Could not complete the action") : "")
                    .help(L10n.text("Panel settings and menu"))
                    .popover(isPresented: $showingError, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(L10n.text("Could not complete the action")).font(.headline)
                            if let error = model.selectedSession?.error {
                                Text(L10n.display(error)).font(.caption).textSelection(.enabled)
                            }
                            if let message = model.message {
                                Text(L10n.display(message)).font(.caption).textSelection(.enabled)
                            }
                            HStack {
                                Button(L10n.text("Open Logs…")) {
                                    showingError = false
                                    model.showLogs()
                                }
                                Spacer()
                                Button(L10n.text("Close")) {
                                    showingError = false
                                    model.message = nil
                                }.keyboardShortcut(.cancelAction)
                            }
                        }.padding(16).frame(width: 300, alignment: .leading)
                    }
                Button {
                    showingDevTools = false
                    model.hidePanel()
                } label: {
                    PanelIcon(symbol: "xmark")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(PanelButtonStyle(width: metrics.icon))
                .accessibilityLabel(L10n.text("Hide Panel"))
                .help(L10n.text("Hide the panel. Option-click the menu bar icon to show it again."))
            }
        }
        .environment(\.panelControlWidth, metrics.icon)
        .padding(model.verticalPanel ? .vertical : .horizontal, PanelMetrics.inset)
        .frame(width: model.panelWidth, height: model.panelHeight)
        .environment(\.locale, L10n.locale)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
        .onChange(of: model.message) { _, message in if message != nil { showingError = true } }
        .onChange(of: model.selectedSession?.launchID) { _, _ in showingDevTools = false }
        .onChange(of: model.checkingLaunchDevice) { _, checking in if checking { showingError = false } }
        .onChange(of: model.selectedSession?.error) { _, error in showingError = error != nil || model.message != nil }
    }
}

private struct DevToolsPanel: View {
    @ObservedObject var model: AppModel
    let open: (String?) -> Void
    @State private var heapBytes: Int64?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("DevTools").font(.headline)
                Spacer()
                if let heapBytes {
                    Text("Dart · " + ByteCountFormatter.string(fromByteCount: heapBytes, countStyle: .memory))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if let session = model.selectedSession, session.hasWork,
                let project = session.launchProject, let device = session.device
            {
                Text("\(project.name) · \(device.name) · \(project.launch.mode.title)")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let session = model.selectedSession, session.canOpenDevTools {
                Divider()
                if session.launchProject?.launch.mode == .debug {
                    tool("Flutter Inspector", icon: "viewfinder", page: "inspector")
                    tool("Debugger", icon: "ladybug", page: "debugger")
                }
                tool("Performance", icon: "gauge.with.dots.needle.67percent", page: "performance")
                tool("CPU Profiler", icon: "cpu", page: "cpu-profiler")
                tool("Memory", icon: "memorychip", page: "memory")
                tool("Network", icon: "network", page: "network")
                tool("Logging", icon: "text.alignleft", page: "logging")
                Divider()
                Button(L10n.text("Open DevTools in Browser"), systemImage: "safari") { open(nil) }
            } else if let session = model.selectedSession, session.hasWork, session.launchProject?.launch.mode != .release {
                Text(L10n.text("Waiting for the DevTools link from Flutter."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(L10n.text("DevTools is available when Flutter provides a link for a Debug or Profile session."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14).frame(width: 290, alignment: .leading)
        .task(id: model.canOpenDevTools) {
            heapBytes = nil
            guard let session = model.selectedSession, session.canOpenDevTools else { return }
            while !Task.isCancelled {
                let bytes = await session.mainIsolateHeapBytes()
                guard !Task.isCancelled, let bytes else { return }
                heapBytes = bytes
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }

    private func tool(_ title: String, icon: String, page: String) -> some View {
        Button { open(page) } label: {
            HStack {
                Image(systemName: icon).frame(width: 20)
                Text(title)
                Spacer()
                Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.text("Open DevTools in Browser"))
    }
}
