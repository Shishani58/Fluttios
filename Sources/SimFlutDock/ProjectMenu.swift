import AppKit
import SimFlutDockCore
import SwiftUI

struct ProjectMenu: View {
    @ObservedObject var model: AppModel
    @Environment(\.panelControlWidth) private var controlWidth
    @State private var showingPicker = false

    private var selection: String {
        guard let project = model.store.selected else { return L10n.text("Open Project") }
        let device = model.selectedDevice?.name ?? L10n.text(project.deviceID == nil ? "Automatic" : "Unavailable")
        return "\(model.store.label(project)) · \(device) · \(model.launchMode.title)"
    }

    var body: some View {
        let showName = controlWidth >= 80
        let iconSize: CGFloat = showName ? 20 : 17
        Button {
            showingPicker.toggle()
        } label: {
            HStack(spacing: PanelMetrics.labelSpacing) {
                model.projectImage(model.store.selected)
                    .resizable().scaledToFit()
                    .frame(width: iconSize, height: iconSize)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .accessibilityHidden(true)
                if showName {
                    Text(
                        model.store.selected.map { model.store.label($0) }
                            ?? L10n.text("Projects")
                    )
                    .font(.callout.weight(.medium))
                    .lineLimit(1).truncationMode(.tail)
                }
            }
            .padding(.horizontal, showName ? 8 : 0)
            .frame(width: controlWidth, height: PanelMetrics.controlHeight)
            .modifier(PanelControlSurface(pressed: showingPicker, bordered: true))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingPicker, arrowEdge: .bottom) {
            ProjectsView(model: model) { showingPicker = false }
        }
        .help(
            L10n.text(
                "{0} — select a project. Running sessions are preserved.",
                selection)
        )
        .accessibilityLabel(L10n.text("Flutter project selection"))
        .accessibilityValue(selection)
    }
}

enum ProjectTileSize: Int, CaseIterable {
    case compact = 112
    case medium = 144
    case large = 168

    static let preferenceKey = "projectTileSize"
    var side: CGFloat { CGFloat(rawValue) }
    var inset: CGFloat {
        switch self {
        case .compact: 6
        case .medium: 8
        case .large: 10
        }
    }
    var title: String {
        switch self {
        case .compact: L10n.text("Compact")
        case .medium: L10n.text("Medium")
        case .large: L10n.text("Large")
        }
    }
}

private enum ProjectLayout {
    static let inset: CGFloat = 14
    static let spacing: CGFloat = 14
    static let headerHeight: CGFloat = 52
    static let captionSpacing: CGFloat = 6
    static let captionHeight: CGFloat = 18
}

struct ProjectsView: View {
    @ObservedObject var model: AppModel
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var detailID: UUID?
    @State private var locatingID: UUID?
    @State private var lookupError: String?
    @State private var search = ""
    @AppStorage(ProjectTileSize.preferenceKey) private var tileSize = ProjectTileSize.compact
    @AppStorage("projectTilesGrid") private var grid = false
    @State private var ranks: [UUID: Int]

    init(model: AppModel, dismiss: @escaping () -> Void) {
        self.model = model
        self.dismiss = dismiss
        // Freeze the order for this visit so Run never moves a row out from under the pointer.
        let order = model.store.recentProjects.map(\.id)
        _ranks = State(
            initialValue: Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) }))
    }

    private var detail: Project? {
        model.store.selectedID == detailID ? model.store.selected : nil
    }

    private var toolProject: Project? {
        guard model.simulatorToolBusy || model.simulatorToolResult != nil else { return nil }
        return model.store.projects.first { $0.id == model.simulatorToolProjectID }
    }

    private var visibleProjects: [Project] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.store.projects.filter {
            query.isEmpty || "\($0.name) \($0.path)".localizedCaseInsensitiveContains(query)
        }.sorted { ranks[$0.id, default: -1] < ranks[$1.id, default: -1] }
    }

    private func navigate(to project: Project?) {
        locatingID = nil
        lookupError = nil
        if let project, model.store.selectedID != project.id {
            guard !model.checkingLaunchDevice else { return }
            model.store.select(project.id)
        }
        let keyboard = NSApp.currentEvent?.type == .keyDown
        withAnimation(reduceMotion || keyboard ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.18)) {
            detailID = project?.id
        }
    }

    private func showApp(_ project: Project) {
        lookupError = nil
        if let device = model.manager.runningSimulator(for: project) {
            locatingID = nil
            dismiss()
            model.showRunningApp(project, on: device)
        } else {
            locatingID = project.id
        }
    }

    private func findApp() async {
        guard let id = locatingID, let project = model.store.projects.first(where: { $0.id == id }) else { return }
        defer { if !Task.isCancelled, locatingID == id { locatingID = nil } }
        do {
            let target = try await model.manager.findRunningApp(for: project)
            guard !Task.isCancelled, locatingID == id, !model.manager.shuttingDown,
                !model.checkingLaunchDevice, !model.simulatorToolBusy, model.store.projects.contains(project)
            else { return }
            let key = SessionKey(projectID: id, deviceID: target.device.id)
            if model.manager.sessions[key]?.state == .stopping || model.manager.rerunningIDs.contains(key) {
                lookupError = L10n.text("Stopping app")
                return
            }
            dismiss()
            model.showExternalApp(on: target.device, bundleID: target.bundleID)
        } catch {
            if !Task.isCancelled, locatingID == id { lookupError = error.localizedDescription }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if detail != nil { Divider() }
            ZStack {
                projectList
                    .opacity(detail == nil ? 1 : 0)
                    .offset(x: detail == nil ? 0 : -20)
                    .disabled(detail != nil)
                    .allowsHitTesting(detail == nil)
                    .accessibilityHidden(detail != nil)
                if let project = detail {
                    DevicePicker(model: model, project: project, close: dismiss)
                        .transition(.opacity.combined(with: .offset(x: 24)))
                }
            }
            .clipped()
            if let message = lookupError ?? model.message ?? model.store.persistenceError
                ?? model.selectedSession?.error
            {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(L10n.display(message)).font(.caption).lineLimit(2).textSelection(.enabled).help(message)
                    Spacer()
                    if lookupError != nil {
                        icon("xmark", "Dismiss message") { lookupError = nil }
                    } else if model.message != nil {
                        icon("xmark", "Dismiss message") { model.message = nil }
                    } else if model.store.persistenceError != nil {
                        icon("gearshape", "Settings") {
                            dismiss()
                            model.showProjectSettings()
                        }
                    } else {
                        Button(L10n.text("Logs")) {
                            dismiss()
                            model.showLogs()
                        }.controlSize(.small)
                    }
                }.padding(.horizontal, 14).frame(height: 46).background(.orange.opacity(0.09))
            }
            if let project = toolProject {
                let result = L10n.display(model.simulatorToolResult ?? L10n.text("Action in progress…"))
                HStack(spacing: 8) {
                    if model.simulatorToolBusy { ProgressView().controlSize(.small) }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.store.label(project)).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                        Text(result).lineLimit(2).textSelection(.enabled)
                    }
                    .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    .help(model.store.label(project) + "\n" + result)
                    if !model.simulatorToolBusy {
                        icon("xmark", "Dismiss message") { model.dismissToolResult() }
                    }
                }.padding(.horizontal, 14).frame(height: 46)
            }
            if detail != nil || model.store.projects.isEmpty {
                Divider()
                footer
            }
        }
        .frame(width: preferredWidth, height: preferredHeight)
        .background {
            if detail != nil { Rectangle().fill(.regularMaterial) } else { ProjectGlassBackground() }
        }
        .environment(\.locale, L10n.locale)
        .task(id: locatingID) { await findApp() }
        .onReceive(model.launchRequested) { dismiss() }
        .onExitCommand {
            if detail != nil { navigate(to: nil) } else { dismiss() }
        }
        .onChange(of: model.store.selectedID) { _, id in
            if id != detailID { detailID = nil }
        }
    }

    private var preferredWidth: CGFloat {
        let count = model.store.projects.count
        guard detail == nil, count > 0 else { return 536 }
        let columns = CGFloat(min(count, grid ? 2 : 5))
        let width = columns * tileSize.side + (columns - 1) * ProjectLayout.spacing + 2 * ProjectLayout.inset
        return min(max(208, width), (NSScreen.main?.visibleFrame.width ?? 1024) - 48)
    }

    private var preferredHeight: CGFloat {
        if detail != nil { return 504 }
        let count = model.store.projects.count
        if count == 0 { return 254 }
        let rows: CGFloat = grid && count > 2 ? 2 : 1
        let rowHeight = tileSize.side + ProjectLayout.captionSpacing + ProjectLayout.captionHeight
        let notice =
            lookupError != nil || model.message != nil || model.store.persistenceError != nil
            || model.selectedSession?.error != nil
        return ProjectLayout.headerHeight + rows * rowHeight + (rows - 1) * ProjectLayout.spacing
            + ProjectLayout.inset + (notice ? 46 : 0) + (toolProject == nil ? 0 : 46)
    }

    private func icon(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 26, height: 26)
                .modifier(PanelControlSurface())
        }.buttonStyle(.plain).help(L10n.text(title)).accessibilityLabel(L10n.text(title))
    }

    private var header: some View {
        let showingTiles = detail == nil && !model.store.projects.isEmpty
        return HStack(spacing: showingTiles ? 8 : 6) {
            if let project = detail {
                icon("chevron.left", "Projects") { navigate(to: nil) }
                    .keyboardShortcut(.cancelAction)
                ProjectBadge(model: model, project: project, size: 25)
                Text(model.store.label(project)).lineLimit(1).truncationMode(.middle)
                    .font(.system(size: 15, weight: .semibold)).help(project.path)
            } else {
                Text(L10n.text("Projects")).font(.system(size: 15, weight: .bold)).padding(.leading, 2)
            }
            Spacer(minLength: 0)
            if detail == nil, model.store.projects.count > 4 {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField(L10n.text(grid ? "Search" : "Search projects or folders"), text: $search)
                        .textFieldStyle(.plain)
                        .onSubmit { if let first = visibleProjects.first { showApp(first) } }
                    if !search.isEmpty {
                        Button {
                            search = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel(L10n.text("Clear search"))
                    }
                }.padding(.horizontal, grid ? 8 : 10).frame(height: 28)
                    .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
                    .frame(maxWidth: 250)
            }
            if let project = detail {
                icon("folder", "Project Folder") { model.openProjectFolder(project) }
                    .disabled(model.simulatorToolBusy)
            } else if !model.store.projects.isEmpty {
                icon("plus", "Open Project") {
                    dismiss()
                    model.openProject()
                }
                .modifier(TileGlass()).keyboardShortcut("o", modifiers: .command)
            }
            icon("gearshape", "Settings") {
                dismiss()
                model.showSettings()
            }
            .modifier(TileGlass()).keyboardShortcut(",", modifiers: .command)
            icon("power", "Quit SimFlutDock") {
                dismiss()
                model.quitApp()
            }
            .modifier(TileGlass()).keyboardShortcut("q", modifiers: .command)
            if detail != nil {
                icon("xmark", "Close", action: dismiss)
            }
        }
        .padding(.horizontal, showingTiles ? ProjectLayout.inset : 8)
        .frame(height: showingTiles ? ProjectLayout.headerHeight : 40)
    }

    private var projectList: some View {
        let projects = visibleProjects
        return VStack(spacing: 0) {
            if projects.isEmpty {
                let empty = model.store.projects.isEmpty
                VStack(spacing: 8) {
                    Image(systemName: empty ? "folder.badge.plus" : "magnifyingglass")
                        .font(.system(size: 28)).foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(L10n.text(empty ? "Open a Flutter Project" : "No matches")).font(.headline)
                    Text(L10n.text(empty ? "Select a folder containing pubspec.yaml." : "Try another name or path."))
                        .foregroundStyle(.secondary).font(.callout)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let tiles = ForEach(projects) { project in
                    ProjectTile(
                        model: model, project: project, size: tileSize, visible: detail == nil, dismiss: dismiss,
                        locating: locatingID == project.id, showDevices: { navigate(to: project) }
                    ) { showApp(project) }
                }
                ScrollView(grid ? .vertical : .horizontal) {
                    Group {
                        if model.store.projects.count == 1 {
                            tiles.frame(width: preferredWidth - 2 * ProjectLayout.inset)
                        } else if grid {
                            LazyVGrid(
                                columns: Array(
                                    repeating: GridItem(.fixed(tileSize.side), spacing: ProjectLayout.spacing),
                                    count: 2), alignment: .leading, spacing: ProjectLayout.spacing
                            ) {
                                tiles
                            }
                        } else {
                            LazyHStack(spacing: ProjectLayout.spacing) { tiles }
                        }
                    }
                    .padding([.horizontal, .bottom], ProjectLayout.inset)
                }.id(search)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if detail != nil {
                Button {
                    dismiss()
                    model.showLogs()
                } label: {
                    Label(L10n.text("Logs"), systemImage: "doc.text")
                }
                Button("DevTools") { model.openDevTools() }.disabled(!model.canOpenDevTools)
            } else {
                Button {
                    dismiss()
                    model.openProject()
                } label: {
                    Label(L10n.text("Open Project"), systemImage: "plus")
                }.keyboardShortcut("o", modifiers: .command)
            }
            Spacer()
            if model.store.selected != nil {
                Button {
                    dismiss()
                    if let key = model.selectedSessionKey { Task { await model.manager.foreground(key) } }
                    model.showPanel()
                } label: {
                    Label(L10n.text("Show Panel"), systemImage: "rectangle.topthird.inset.filled")
                }
            }
        }
        .buttonStyle(.borderless).font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 16).frame(height: 46)
    }
}

private struct ProjectBadge: View {
    @ObservedObject var model: AppModel
    let project: Project
    let size: CGFloat
    var reserveControls = false

    var body: some View {
        Group {
            if let icon = model.projectIcons[project.path] {
                let artwork = Image(nsImage: icon).resizable().scaledToFit()
                // Extend the icon's base color behind the controls without covering its lettering.
                if reserveControls, let source = icon.cgImage(forProposedRect: nil, context: nil, hints: nil),
                    let base = source.cropping(
                        to: CGRect(x: source.width / 2, y: source.height - 1, width: 1, height: 1))
                {
                    Image(decorative: base, scale: 1).resizable().overlay {
                        artwork.frame(width: size - 34, height: size - 34)
                            .offset(y: -5)
                    }
                } else {
                    artwork
                }
            } else {
                let colors: [Color] = [.teal, .indigo, .purple, .pink, .blue, .orange]
                let tint = colors[project.name.utf8.reduce(0) { ($0 + Int($1)) % colors.count }]
                Text(String(project.name.prefix(1)).uppercased())
                    .font(.system(size: size * 0.48, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(tint.gradient)
            }
        }.frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct ProjectGlassBackground: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        let dark = scheme == .dark
        ZStack {
            if opaque { Color(nsColor: .windowBackgroundColor) } else { Rectangle().fill(.thinMaterial) }
            LinearGradient(
                colors: dark
                    ? [
                        Color(red: 0.10, green: 0.22, blue: 0.43), Color(red: 0.04, green: 0.10, blue: 0.23),
                        Color(red: 0.14, green: 0.20, blue: 0.44),
                    ]
                    : [
                        Color(red: 0.77, green: 0.87, blue: 1), Color(red: 0.58, green: 0.77, blue: 1),
                        Color(red: 0.80, green: 0.78, blue: 1),
                    ],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ).opacity(opaque ? 0.2 : 0.68)
        }
    }
}

struct TileGlass: ViewModifier {
    var radius: CGFloat = 10
    var overIcon = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let dark = scheme == .dark
        content
            .background {
                if overIcon {
                    if !opaque { shape.fill(.ultraThinMaterial) }
                    shape.fill(Color(red: 0.05, green: 0.10, blue: 0.18).opacity(opaque ? 1 : 0.42))
                    shape.fill(
                        LinearGradient(colors: [.white.opacity(0.16), .clear], startPoint: .top, endPoint: .bottom)
                    )
                    .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
                } else if opaque {
                    shape.fill(Color(nsColor: .controlBackgroundColor))
                } else {
                    shape.fill(
                        LinearGradient(
                            colors: [.white.opacity(dark ? 0.16 : 0.49), .white.opacity(dark ? 0.055 : 0.24)],
                            startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
                }
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            .white.opacity(dark ? 0.46 : 0.86),
                            .white.opacity(0.13), .white.opacity(0.32),
                        ], startPoint: .topLeading,
                        endPoint: .bottomTrailing), lineWidth: 0.8
                ).allowsHitTesting(false)
            }
    }
}

struct ProjectTile: View {
    @ObservedObject var model: AppModel
    let project: Project
    let size: ProjectTileSize
    let visible: Bool
    let dismiss: () -> Void
    var locating = false
    var showDevices: () -> Void = {}
    let action: () -> Void
    @State private var choosingDevice = false
    @State private var choosingMode = false
    @State private var heapBytes: Int64?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var device: SimulatorDevice? { model.device(for: project) }
    private var session: FlutterSession? { model.session(for: project) }
    private var activeCount: Int {
        model.manager.deviceSessions(for: project.id).filter(\.hasWork).count
    }
    private var deviceTitle: String {
        let name = device?.name ?? L10n.text(project.deviceID == nil ? "Automatic" : "Device unavailable")
        return activeCount > 1 ? name + " · " + L10n.text("Active sessions: {0}", String(activeCount)) : name
    }
    private var changedMode: Bool {
        session?.hasWork == true && session?.launchProject?.launch.mode != project.launch.mode
    }
    private var status: String {
        if let error = session?.error { return error }
        if let progress = session?.progressMessage { return progress }
        if activeCount > 0 { return L10n.text("Active sessions: {0}", String(activeCount)) }
        return L10n.text("Not running")
    }
    private var statusColor: Color {
        if session?.error != nil || session?.state.isBusy == true { return .orange }
        return activeCount > 0 ? .green : Color(white: 0.72)
    }

    private var sessionBusy: Bool {
        guard let key = model.sessionKey(for: project) else { return false }
        return model.manager.rerunningIDs.contains(key) || model.manager.foregroundIDs.contains(key)
    }

    private var selectorHeight: CGFloat { size == .large ? 27 : 23 }
    @AppStorage("projectTilesOnHover") private var onHoverOnly = false
    @State private var hovering = false
    @FocusState private var focused: Bool

    private var showControls: Bool {
        !onHoverOnly || hovering || focused || choosingMode || choosingDevice
            || NSWorkspace.shared.isVoiceOverEnabled || NSApp.isFullKeyboardAccessEnabled
    }

    var body: some View {
        let label = model.store.label(project)
        let simulator = model.manager.runningSimulator(for: project)
        let showTitle =
            simulator.map { L10n.text("Show {0} on {1}", label, $0.name) }
            ?? L10n.text("Show {0} in Simulator", label)
        VStack(spacing: ProjectLayout.captionSpacing) {
            ZStack {
                launchButton
                VStack(spacing: 0) {
                    HStack(spacing: 4) {
                        HStack(spacing: 4) {
                            deviceButton
                            modeButton
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .opacity(showControls ? 1 : 0)
                        .allowsHitTesting(showControls)
                        .disabled(model.checkingLaunchDevice || model.simulatorToolBusy || model.manager.shuttingDown)
                        Circle().fill(statusColor).frame(width: 8, height: 8)
                            .overlay(Circle().stroke(.black.opacity(0.28), lineWidth: 1))
                            .padding(.trailing, 3).help(status)
                            .animation(reduceMotion ? nil : PanelMetrics.feedback, value: statusColor)
                    }
                    Spacer()
                    TileActions(
                        model: model, project: project, size: size, dismiss: dismiss, showDevices: showDevices,
                        sessionBusy: sessionBusy
                    )
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .opacity(showControls ? 1 : 0)
                    .allowsHitTesting(showControls)
                }
                .padding(size.inset)
                .environment(\.colorScheme, .dark)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: showControls)
            }
            .frame(width: size.side, height: size.side)
            .onHover { hovering = $0 }
            .overlay(
                RoundedRectangle(cornerRadius: size.side * 0.24, style: .continuous)
                    .strokeBorder(.white.opacity(0.24), lineWidth: 0.75).allowsHitTesting(false))
            Button(action: action) {
                Text(label).font(.system(size: size == .large ? 13 : 12, weight: .semibold)).lineLimit(1)
                    .truncationMode(.middle).frame(width: size.side, height: ProjectLayout.captionHeight)
            }
            .buttonStyle(.plain).accessibilityLabel(showTitle).accessibilityValue(status)
            .disabled(model.checkingLaunchDevice || model.simulatorToolBusy || model.manager.shuttingDown)
            .help(
                [
                    showTitle, project.path, status,
                    heapBytes.map {
                        "Dart " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .memory)
                    },
                ].compactMap { $0 }.joined(separator: "\n"))
        }
        .contentShape(Rectangle())
        .focused($focused)
        .task(id: [session?.id.uuidString ?? "", session?.state.rawValue ?? "", String(visible)]) {
            heapBytes = nil
            guard visible, session?.state == .running else { return }
            while !Task.isCancelled {
                let value = await session?.mainIsolateHeapBytes()
                guard !Task.isCancelled else { return }
                heapBytes = value
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }

    private var launchButton: some View {
        let running = session?.hasWork == true
        let busy = locating || sessionBusy || session?.state.isBusy == true
            || (model.checkingLaunchDevice && model.store.selectedID == project.id)
        let diameter = size.side * 0.32
        let help = running
            ? L10n.text("Smart Run — update the app, restarting or rebuilding if needed")
            : L10n.text("Run — start a new {0} session on the selected device", project.launch.mode.title)
        return Button {
            model.smartRun(project)
        } label: {
            ProjectBadge(model: model, project: project, size: size.side, reserveControls: !onHoverOnly)
                .contentShape(Rectangle())
                .overlay {
                    if busy || hovering || focused {
                        Group {
                            if busy && !reduceMotion {
                                ProgressView().controlSize(.small).environment(\.isEnabled, true)
                            } else {
                                Image(systemName: busy ? "hourglass" : running ? "arrow.clockwise" : "play.fill")
                                    .font(.system(size: diameter * 0.48, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(width: diameter, height: diameter)
                        .modifier(TileGlass(radius: diameter / 2, overIcon: true))
                        .environment(\.colorScheme, .dark)
                        .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(
            busy || model.checkingLaunchDevice || model.simulatorToolBusy || model.manager.shuttingDown
                || !(session.map { $0.canRun || $0.canRerun } ?? true))
        .accessibilityLabel(
            L10n.text(running ? "Smart Run" : "Run") + ", " + model.store.label(project) + ", " + deviceTitle)
        .accessibilityValue(status)
        .help(session?.progressMessage ?? help + "\n" + deviceTitle)
    }

    private var deviceButton: some View {
        Button {
            choosingDevice.toggle()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: activeCount > 1 ? "rectangle.stack" : device?.symbol ?? "display")
                    .font(.system(size: size == .large ? 15 : 13, weight: .medium))
                    .frame(width: size == .large ? 17 : 14)
                if activeCount > 1 {
                    Text(String(activeCount)).font(.system(size: 11, weight: .semibold)).monospacedDigit()
                } else {
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                }
            }
            .padding(.horizontal, 7).frame(height: selectorHeight)
            .modifier(PanelControlSurface(pressed: choosingDevice))
            .modifier(TileGlass(radius: 14, overIcon: true))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.text("Select a device") + ", " + project.name)
        .accessibilityValue(deviceTitle).help(deviceTitle)
        .devicePopover(isPresented: $choosingDevice, controlsVisible: showControls) {
            TileDevicePicker(model: model, project: project) { choosingDevice = false }
        }
    }

    private var modeButton: some View {
        Button {
            choosingMode.toggle()
        } label: {
            HStack(spacing: 3) {
                if size == .compact {
                    Image(systemName: project.launch.mode.symbol)
                        .font(.system(size: 12, weight: .medium)).frame(width: 14)
                } else {
                    Text(project.launch.mode.title).font(.system(size: size == .large ? 12 : 11, weight: .medium))
                        .lineLimit(1).minimumScaleFactor(0.9)
                }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }.padding(.leading, size == .compact ? 7 : 8).padding(.trailing, 7).frame(height: selectorHeight)
                .modifier(TileGlass(radius: 14, overIcon: true))
                .modifier(PanelControlSurface(pressed: choosingMode))
        }
        .buttonStyle(.plain)
        .help(
            project.launch.mode.title + " · "
                + L10n.text(changedMode ? "To apply the selected mode, press Rerun." : "Launch Mode")
        )
        .accessibilityLabel(L10n.text("Launch Mode") + ", " + project.name)
        .accessibilityValue(project.launch.mode.title)
        .popover(isPresented: $choosingMode, arrowEdge: .bottom) {
            TileModePicker(model: model, project: project) { choosingMode = false }
        }
    }
}

struct TileModePicker: View {
    @ObservedObject var model: AppModel
    let project: Project
    let close: () -> Void

    var body: some View {
        VStack(spacing: 2) {
            ForEach(LaunchMode.allCases, id: \.self) { mode in
                let selected = mode == project.launch.mode
                let available = mode.supports(model.device(for: project))
                Button {
                    model.chooseLaunchMode(mode, for: project)
                    close()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: mode.symbol).frame(width: 18).accessibilityHidden(true)
                        Text(mode.title)
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark").font(.system(size: 12, weight: .bold))
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 10).frame(height: 32)
                    .modifier(PanelControlSurface())
                }
                .buttonStyle(.plain).disabled(!available || model.checkingLaunchDevice)
                .accessibilityValue(L10n.text(selected ? "Selected" : "Not selected"))
                .help(available ? mode.title : L10n.text("Choose a physical device for this mode."))
            }
        }.padding(6).frame(width: 178).background(.regularMaterial)
    }
}
