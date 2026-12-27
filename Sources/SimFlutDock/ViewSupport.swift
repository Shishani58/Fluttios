import AppKit
import SimFlutDockCore
import SwiftUI

enum PickerMetrics {
    static let width: CGFloat = 360
}

extension LaunchMode {
    var symbol: String {
        switch self {
        case .debug: return "ladybug"
        case .profile: return "gauge.with.dots.needle.50percent"
        case .release: return "shippingbox"
        }
    }
}

extension SimulatorDevice {
    var symbol: String {
        switch targetPlatform {
        case "ios": return name.localizedCaseInsensitiveContains("ipad") ? "ipad" : "iphone"
        case let platform where platform.hasPrefix("android"): return "smartphone"
        case "darwin", "windows", "linux": return "desktopcomputer"
        case let platform where platform.hasPrefix("web"): return "globe"
        default: return "display"
        }
    }
}

struct PanelMetrics {
    static let controlSize: CGFloat = 36
    static let controlHeight: CGFloat = 34
    static let rowHeight: CGFloat = 48
    static let groupSpacing: CGFloat = 8
    static let labelSpacing: CGFloat = 8
    static let inset: CGFloat = 7
    static let feedback = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.16)
    static let dragWidth: CGFloat = 6

    let spacing: CGFloat
    let icon: CGFloat
    let run: CGFloat
    let project: CGFloat
    let logs: CGFloat
    let devTools: CGFloat
    let stop: CGFloat

    init(width: CGFloat, vertical: Bool) {
        let separators = 2 * (2 * Self.dragWidth + 1)
        let available = width - 2 * Self.inset - separators
        let narrow = !vertical && available < 3 * Self.groupSpacing + 7 * Self.controlSize
        spacing = narrow ? 4 : Self.groupSpacing
        let budget = available - 3 * spacing
        let base = narrow ? min(Self.controlSize, max(24, floor(budget / 7))) : Self.controlSize
        var extra = vertical || narrow ? 0 : max(0, budget - 7 * base - 4)
        func expand(to target: CGFloat) -> CGFloat {
            let added = min(extra, target - base)
            extra -= added
            return base + added
        }

        // Prioritize Smart Run and the project, then share spare space across the row.
        let runWidth = expand(to: 126)
        let projectWidth = expand(to: 114)
        let logsWidth = expand(to: 68)
        let toolsWidth = expand(to: 92)
        let stopWidth = expand(to: 70)
        let padding = min(16, extra / 10)
        icon = base + padding / 2
        run = runWidth + padding
        project = min(200, projectWidth + extra - padding * 5)
        logs = logsWidth + padding
        devTools = toolsWidth + padding
        stop = stopWidth + padding
    }
}

private struct PanelControlWidthKey: EnvironmentKey {
    static let defaultValue = PanelMetrics.controlSize
}

extension EnvironmentValues {
    var panelControlWidth: CGFloat {
        get { self[PanelControlWidthKey.self] }
        set { self[PanelControlWidthKey.self] = newValue }
    }
}

struct PanelIcon: View {
    let symbol: String
    @Environment(\.panelControlWidth) private var controlWidth
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: controlWidth > PanelMetrics.controlSize ? 16 : 14, weight: .medium))
            .imageScale(.medium)
            .frame(width: 18, height: 18)
            .accessibilityHidden(true)
    }
}

struct PanelLabelStyle: LabelStyle {
    var shortTitle: String?

    func makeBody(configuration: Configuration) -> some View {
        func labeled(_ title: some View) -> some View {
            HStack(spacing: PanelMetrics.labelSpacing) {
                configuration.icon
                title.font(.callout.weight(.medium)).lineLimit(1)
            }
            // The symbol's 18-point frame already includes some leading space.
            .padding(.leading, 4)
            .padding(.trailing, 8)
            .fixedSize()
        }
        return ViewThatFits(in: .horizontal) {
            labeled(configuration.title)
            if let shortTitle { labeled(Text(shortTitle)) }
            configuration.icon
        }
    }
}

struct PanelControlSurface: ViewModifier {
    var active = true
    var pressed = false
    var bordered = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .background {
                if active {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary)
                        .opacity(enabled && pressed ? 0.15 : enabled && hovered ? 0.09 : bordered ? 0.045 : 0)
                        .animation(reduceMotion ? nil : PanelMetrics.feedback, value: hovered)
                        .animation(reduceMotion ? nil : PanelMetrics.feedback, value: pressed)
                }
            }
            .contentShape(Rectangle())
            .onHover { hovered = active && $0 }
    }
}

struct PanelButtonStyle: ButtonStyle {
    let width: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        PanelButtonContent(configuration: configuration, controlWidth: width)
    }
    private struct PanelButtonContent: View {
        let configuration: ButtonStyle.Configuration
        @Environment(\.isEnabled) private var enabled
        let controlWidth: CGFloat
        var body: some View {
            configuration.label
                .frame(width: controlWidth, height: PanelMetrics.controlHeight)
                .modifier(PanelControlSurface(pressed: configuration.isPressed))
                .opacity(enabled ? 1 : 0.35)
        }
    }
}

struct TileActions: View {
    @ObservedObject var model: AppModel
    let project: Project
    let size: ProjectTileSize
    let dismiss: () -> Void
    let showDevices: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var actionSize: CGSize {
        // Four equal targets share the row with two 4 pt gaps while running.
        switch size {
        case .compact: return CGSize(width: 23, height: 23)
        case .medium: return CGSize(width: 30, height: 26)
        case .large: return CGSize(width: 35, height: 30)
        }
    }

    private var session: FlutterSession? { model.session(for: project) }
    private var device: SimulatorDevice? { model.device(for: project) }
    private var target: String { device?.name ?? L10n.text(project.deviceID == nil ? "Automatic" : "Unavailable") }
    private var locked: Bool { model.manager.shuttingDown || model.simulatorToolBusy || model.checkingLaunchDevice }
    private var sessionBusy: Bool {
        guard let key = model.sessionKey(for: project) else { return false }
        return model.manager.rerunningIDs.contains(key) || model.manager.foregroundIDs.contains(key)
    }

    var body: some View {
        let running = session?.hasWork == true
        let busy =
            session?.state.isBusy == true || sessionBusy
            || (model.checkingLaunchDevice && model.store.selectedID == project.id)
        HStack(spacing: 4) {
            HStack(spacing: 0) {
                Button {
                    model.smartRun(project)
                } label: {
                    HStack(spacing: 4) {
                        if busy && !reduceMotion {
                            ProgressView().controlSize(.small).environment(\.isEnabled, true)
                        } else {
                            Image(systemName: busy ? "hourglass" : running ? "arrow.clockwise" : "play.fill")
                        }
                        if !running && size != .compact { Text(L10n.text("Run")).lineLimit(1) }
                    }
                    .frame(maxWidth: .infinity, minHeight: actionSize.height)
                    .modifier(PanelControlSurface())
                }
                .disabled(busy || !(session.map { $0.canRun || $0.canRerun } ?? true))
                .accessibilityLabel(L10n.text(running ? "Smart Run" : "Run") + ", " + project.name + ", " + target)
                .help(session?.progressMessage ?? L10n.text(running ? "Smart Run" : "Run") + " · " + target)
                if running {
                    launchMenu.disabled(busy)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(.primary.opacity(0.25)).frame(width: 1, height: 16)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                }
            }
            .modifier(TileGlass(radius: 14, overIcon: true))

            if let session, running {
                Button {
                    session.stop()
                } label: {
                    Image(systemName: "stop.fill").foregroundStyle(.red)
                        .frame(width: actionSize.width, height: actionSize.height)
                        .modifier(PanelControlSurface())
                        .modifier(TileGlass(radius: 14, overIcon: true))
                }
                .disabled(!session.canStop || sessionBusy)
                .accessibilityLabel(project.name + ", " + L10n.text("Stop on {0}", target))
                .help(L10n.text("Stop on {0}", target))
            }
            moreMenu(running: running)
        }
        .buttonStyle(.plain)
        .font(.system(size: size == .large ? 13 : 11, weight: .semibold))
        .frame(height: actionSize.height)
        .disabled(locked)
    }

    private var launchMenu: some View {
        Menu {
            Button(L10n.text("Automatic"), systemImage: "checkmark") { model.smartRun(project) }
            Divider()
            Button(L10n.text("Hot Reload"), systemImage: "bolt") {
                if model.selectProject(project) { model.restart(full: false) }
            }.disabled(session?.canRestart != true)
            Button(L10n.text("Hot Restart"), systemImage: "arrow.clockwise") {
                if model.selectProject(project) { model.restart(full: true) }
            }.disabled(session?.canRestart != true)
            Button(L10n.text("Rerun"), systemImage: "play") {
                if model.selectProject(project) { model.run() }
            }.disabled(session?.canRerun != true)
        } label: {
            Color.clear.frame(width: actionSize.width, height: actionSize.height).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .frame(width: actionSize.width, height: actionSize.height)
        .overlay {
            Image(systemName: "chevron.down").font(.system(size: size == .large ? 11 : 10, weight: .semibold))
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .modifier(PanelControlSurface())
        .accessibilityLabel(L10n.text("Launch actions") + ", " + project.name)
        .help(L10n.text("Launch actions"))
    }

    private func open(_ action: () -> Void) {
        guard model.selectProject(project) else { return }
        dismiss()
        action()
    }

    private func moreMenu(running: Bool) -> some View {
        let width = size == .compact && !running ? CGFloat(48) : actionSize.width
        return Menu {
            Button(L10n.text("Devices"), systemImage: "iphone", action: showDevices)
            Button(L10n.text("Logs"), systemImage: "doc.text") { open(model.showLogs) }
            Button("DevTools", systemImage: "wrench") { open(model.openDevTools) }
                .disabled(session?.canOpenDevTools != true)
            Button(L10n.text("Show Panel"), systemImage: "rectangle.topthird.inset.filled") {
                open {
                    if let key = model.selectedSessionKey { Task { await model.manager.foreground(key) } }
                    model.showPanel()
                }
            }
            Divider()
            Button(L10n.text("Project Folder"), systemImage: "folder") { model.openProjectFolder(project) }
            Button(L10n.text("App Data"), systemImage: "externaldrive") {
                model.openProjectDataFolder(project.id)
            }.disabled(device?.isIOSSimulator != true || session?.state.isBusy == true)
            if device?.isIOSSimulator == true {
                Button(L10n.text("Reset app permissions"), systemImage: "lock.rotation") {
                    model.resetProjectPermissions(project.id)
                }.disabled(session?.hasWork == true || sessionBusy)
            }
            Divider()
            Button(L10n.text("Project Settings"), systemImage: "gearshape") { open(model.showProjectSettings) }
        } label: {
            Color.clear.frame(width: width, height: actionSize.height).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .frame(width: width, height: actionSize.height)
        .overlay {
            Image(systemName: "ellipsis").allowsHitTesting(false).accessibilityHidden(true)
        }
        .modifier(PanelControlSurface()).modifier(TileGlass(radius: 14, overIcon: true))
        .accessibilityLabel(L10n.text("Tools") + ", " + project.name)
        .help(L10n.text("Tools"))
    }
}
