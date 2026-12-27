import AppKit
import Combine
import ImageIO
import ServiceManagement
import SimFlutDockCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class BackgroundLaunch: ObservableObject {
    @Published private(set) var status = SMAppService.Status.notRegistered
    @Published private(set) var error: String?
    private let service = SMAppService.loginItem(identifier: "com.fluttios.helper")
    var enabled: Bool { status == .enabled }
    var title: String {
        switch status {
        case .enabled: return L10n.text("Helper enabled")
        case .requiresApproval: return L10n.text("Allow the helper in System Settings → General → Login Items")
        case .notFound: return L10n.text("Helper not found. Open the built SimFlutDock.app from /Applications.")
        default: return L10n.text("Automatic launch disabled")
        }
    }
    init() { refresh() }
    func refresh() { status = service.status }
    func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name("com.fluttios.helper.quit"), object: nil, userInfo: nil, deliverImmediately: true)
            }
            error = nil
        } catch { self.error = error.localizedDescription }
        refresh()
    }
    func systemSettings() { SMAppService.openSystemSettingsLoginItems() }
}

@MainActor final class AppModel: ObservableObject {
    @Published var language = L10n.language {
        didSet { if language != L10n.language { L10n.language = language } }
    }
    @Published private(set) var languageRevision = 0
    var languageDidChange: () -> Void = {}
    let store = ProjectStore()
    let simulators = SimulatorService()
    let tracker = SimulatorWindowTracker()
    let background = BackgroundLaunch()
    let updater = AppUpdater()
    let manager: SessionManager
    @Published var globalSDK: String = UserDefaults.standard.string(forKey: "globalSDK") ?? "" {
        didSet { UserDefaults.standard.set(globalSDK, forKey: "globalSDK") }
    }
    @Published var freePanel =
        UserDefaults.standard.bool(forKey: "attachedPanelBehaviorV2")
        ? UserDefaults.standard.bool(forKey: "freePanel") : false
    {
        didSet { UserDefaults.standard.set(freePanel, forKey: "freePanel") }
    }
    @Published var toggleUnboundPanelFromTray = UserDefaults.standard.bool(forKey: "toggleUnboundPanelFromTray") {
        didSet { UserDefaults.standard.set(toggleUnboundPanelFromTray, forKey: "toggleUnboundPanelFromTray") }
    }
    @Published var attachmentStatus = ""
    @Published var panelWindowBindings: [String: UUID] = [:]
    @Published var panelWidth: CGFloat = 344
    @Published var actualPanelSide: PanelSide?
    @Published var panelSide = PanelSide(rawValue: UserDefaults.standard.string(forKey: "panelSide") ?? "") ?? .above {
        didSet { UserDefaults.standard.set(panelSide.rawValue, forKey: "panelSide") }
    }
    @Published private(set) var pinnedSimulatorIDs = Set(
        UserDefaults.standard.stringArray(forKey: "pinnedSimulatorIDs") ?? [])
    {
        didSet { UserDefaults.standard.set(pinnedSimulatorIDs.sorted(), forKey: "pinnedSimulatorIDs") }
    }
    @Published private(set) var bootingSimulatorIDs: Set<String> = []
    @Published private(set) var simulatorBootError: String?
    @Published var message: String?
    @Published private(set) var checkingLaunchDevice = false
    @Published private(set) var simulatorToolBusy = false
    @Published private(set) var simulatorToolResult: String?
    @Published private(set) var simulatorToolProjectID: UUID?
    @Published var checkingTools = false
    @Published var settingsDestination: SettingsDestination = .general
    var showSettings: () -> Void = {}
    func showProjectSettings() {
        settingsDestination = .projects
        showSettings()
    }
    var showLogs: () -> Void = {}
    @Published var inspectedLogKey: SessionKey?
    var showPanel: () -> Void = {}
    var hidePanel: () -> Void = {}
    var quitApp: () -> Void = {}
    var dragPanel: (NSEvent) -> Void = { _ in }
    var bindWindow: (UUID) -> Void = { _ in }
    var resetPanel: () -> Void = {}
    private var externalAppTask: Task<Void, Never>?
    private var subscriptions = Set<AnyCancellable>()
    @Published private(set) var projectIcons: [String: NSImage] = [:]
    private var loadedIconPaths = Set<String>()
    private var iconLoadTask: Task<Void, Never>?

    func projectImage(_ project: Project?) -> Image {
        if let project, let icon = projectIcons[project.path] { return Image(nsImage: icon) }
        return Image(systemName: "folder")
    }

    private func loadProjectIcons(_ paths: [String]) {
        iconLoadTask?.cancel()
        let retainedPaths = Set(paths)
        projectIcons = projectIcons.filter { retainedPaths.contains($0.key) }
        loadedIconPaths.formIntersection(retainedPaths)
        let missing = paths.filter { !loadedIconPaths.contains($0) }
        guard !missing.isEmpty else { return }
        iconLoadTask = Task { [weak self] in
            let images = await Task.detached(priority: .utility) {
                var images: [String: Data] = [:]
                for path in missing {
                    for url in ProjectIconSource.candidates(projectPath: path) {
                        // Decode only a menu-sized thumbnail, off the UI thread.
                        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                            let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                                source, 0,
                                [
                                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                                    kCGImageSourceThumbnailMaxPixelSize: 392,
                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                ] as CFDictionary)
                        else { continue }
                        let data = NSMutableData()
                        guard
                            let destination = CGImageDestinationCreateWithData(
                                data, UTType.png.identifier as CFString, 1, nil)
                        else { continue }
                        CGImageDestinationAddImage(destination, thumbnail, nil)
                        guard CGImageDestinationFinalize(destination) else { continue }
                        images[path] = data as Data
                        break
                    }
                }
                return images
            }.value
            guard !Task.isCancelled, let self else { return }
            for (path, data) in images {
                guard let image = NSImage(data: data) else { continue }
                image.size = NSSize(width: 18, height: 18)
                self.projectIcons[path] = image
            }
            self.loadedIconPaths.formUnion(missing)
        }
    }
    func device(for project: Project) -> SimulatorDevice? {
        guard let id = project.deviceID else { return AutomaticDeviceSelection.device(from: simulators.devices) }
        if let discovered = simulators.devices.first(where: { $0.id == id }) { return discovered }
        let session = manager.sessions[SessionKey(projectID: project.id, deviceID: id)]
        return session?.hasWork == true ? session?.device : nil
    }
    func sessionKey(for project: Project) -> SessionKey? {
        guard let deviceID = project.deviceID ?? device(for: project)?.id else { return nil }
        return SessionKey(projectID: project.id, deviceID: deviceID)
    }
    func session(for project: Project) -> FlutterSession? {
        sessionKey(for: project).flatMap { manager.sessions[$0] }
    }
    var selectedSessionKey: SessionKey? { store.selected.flatMap { sessionKey(for: $0) } }
    var selectedSession: FlutterSession? { selectedSessionKey.flatMap { manager.sessions[$0] } }
    var verticalPanel: Bool { actualPanelSide?.isVertical == true }
    var panelHeight: CGFloat { verticalPanel ? 324 : horizontalPanelHeight }
    var launchBusy: Bool { checkingLaunchDevice || selectedSession?.state.isBusy == true }
    var launchProgressMessage: String? {
        checkingLaunchDevice ? L10n.text("Searching for devices…") : selectedSession?.progressMessage
    }
    var horizontalPanelHeight: CGFloat { 48 }
    var selectedDevice: SimulatorDevice? {
        store.selected.flatMap { device(for: $0) }
    }
    var simulatorToolDevice: SimulatorDevice? {
        guard let device = selectedDevice else { return nil }
        return simulators.devices.first { $0.id == device.id } ?? device
    }
    var physicalTarget: Bool { selectedDevice?.isPhysical ?? store.selected?.deviceIsPhysical ?? false }
    var standaloneTarget: Bool {
        if let device = selectedDevice { return !device.isIOSSimulator }
        return physicalTarget || (store.selected?.devicePlatform.map { $0 != "ios" } ?? false)
    }
    var panelBindingKey: String { selectedDevice?.id ?? store.selected?.deviceID ?? "unselected" }
    var manualPanelWindowID: UUID? {
        guard tracker.trusted, let id = panelWindowBindings[panelBindingKey],
            tracker.windows.contains(where: { $0.id == id })
        else { return nil }
        return id
    }
    // Manual attachment controls panel placement, independently of the Flutter target.
    var standalonePanel: Bool { freePanel || (standaloneTarget && manualPanelWindowID == nil) }
    var launchMode: LaunchMode {
        return store.selected?.launch.mode ?? .debug
    }
    private var deviceScan: (project: Project?, sdk: String, task: Task<Void, Never>)?
    func refreshDevices(for target: Project? = nil) async {
        // The picker and Run can request the same discovery at the same time.
        while let scan = deviceScan {
            await scan.task.value
            let requested = target ?? store.selected
            if scan.project?.id == requested?.id, scan.project?.path == requested?.path,
                scan.project?.sdkPath == requested?.sdkPath, scan.sdk == globalSDK
            {
                return
            }
        }
        guard !Task.isCancelled else { return }
        let project = target ?? store.selected
        let sdk = globalSDK
        let task = Task {
            defer { deviceScan = nil }
            // SessionManager may be refreshing after a launch.
            while simulators.refreshing { try? await Task.sleep(for: .milliseconds(100)) }
            await simulators.refresh(project: project, globalSDK: sdk)
        }
        deviceScan = (project, sdk, task)
        await task.value
    }
    func toggleSimulatorPin(_ device: SimulatorDevice) {
        guard device.isIOSSimulator else { return }
        if !pinnedSimulatorIDs.insert(device.id).inserted { pinnedSimulatorIDs.remove(device.id) }
    }
    func bootSimulator(_ device: SimulatorDevice) {
        guard device.isIOSSimulator, device.isAvailable, device.state == "Shutdown",
            bootingSimulatorIDs.insert(device.id).inserted
        else { return }
        simulatorBootError = nil
        Task {
            defer { bootingSimulatorIDs.remove(device.id) }
            do {
                try await simulators.boot(device)
                // A refresh already in flight may contain the pre-boot state.
                while simulators.refreshing { try await Task.sleep(for: .milliseconds(100)) }
                await refreshDevices()
            } catch {
                simulatorBootError = L10n.text(
                    "Could not start {0}: {1}", "\(device.name)", "\(error.localizedDescription)")
            }
        }
    }
    func followSession(windowTitle: String) {
        guard !checkingLaunchDevice, !simulatorToolBusy, !manager.shuttingDown, externalAppTask == nil,
            manager.foregroundIDs.isEmpty,
            let key = AutomaticPanelBinding.session(
                for: windowTitle, devices: simulators.devices,
                active: manager.sessions.compactMap { $0.value.hasWork ? $0.key : nil }),
            key != selectedSessionKey, let session = manager.sessions[key], let device = session.device,
            store.projects.contains(where: { $0.id == key.projectID })
        else { return }
        // Selecting normally would raise the simulator again and feed back into focus tracking.
        if store.selectedID != key.projectID { store.select(key.projectID) }
        setTarget(device)
    }
    func selectProject(_ project: Project) -> Bool {
        guard !manager.shuttingDown, !checkingLaunchDevice, !simulatorToolBusy,
            store.projects.contains(where: { $0.id == project.id })
        else { return false }
        if store.selectedID != project.id { store.select(project.id) }
        return true
    }
    func chooseDevice(_ device: SimulatorDevice?, for project: Project) {
        guard selectProject(project) else { return }
        chooseDevice(device)
    }
    func showRunningApp(_ project: Project, on device: SimulatorDevice) {
        let key = SessionKey(projectID: project.id, deviceID: device.id)
        guard device.isIOSSimulator, let session = manager.sessions[key], session.state == .running,
            selectProject(project)
        else { return }
        externalAppTask?.cancel()
        externalAppTask = nil
        if store.selected?.deviceID != device.id { setTarget(device) }
        let launchID = session.launchID
        Task {
            guard selectedSessionKey == key, session.launchID == launchID else { return }
            await manager.foreground(key)
            guard selectedSessionKey == key, session.launchID == launchID, session.state == .running else { return }
            revealSimulator(device)
        }
    }
    func showExternalApp(on device: SimulatorDevice, bundleID: String) {
        // The simulator can also host an unrelated managed session. Ignore its focus event.
        externalAppTask?.cancel()
        externalAppTask = Task {
            defer { if !Task.isCancelled { externalAppTask = nil } }
            do {
                try Task.checkCancellation()
                try await simulators.foreground(deviceID: device.id, bundleID: bundleID)
                try Task.checkCancellation()
                revealSimulator(device)
            } catch {
                guard !Task.isCancelled else { return }
                message = L10n.text("Could not bring the app to the foreground: {0}", error.localizedDescription)
            }
        }
    }
    private func revealSimulator(_ device: SimulatorDevice) {
        tracker.refresh()
        let windows = tracker.matching(device, knownDevices: simulators.devices)
        if windows.count == 1 { tracker.reveal(windows[0]) }
    }
    func chooseDevice(_ device: SimulatorDevice?) {
        guard !checkingLaunchDevice, !simulatorToolBusy, !manager.shuttingDown else { return }
        setTarget(device)
    }
    private func setTarget(_ device: SimulatorDevice?) {
        guard var project = store.selected else { return }
        if let device, project.deviceID != device.id,
            let active = manager.sessions[SessionKey(projectID: project.id, deviceID: device.id)],
            active.hasWork, let mode = active.launchProject?.launch.mode
        {
            project.launch.setMode(mode)
        }
        project.deviceID = device?.id
        project.deviceIsPhysical = device?.isPhysical
        project.devicePlatform = device?.targetPlatform
        if !project.launch.mode.supports(device) { project.launch.setMode(.debug) }
        store.update(project)
    }
    func chooseLaunchMode(_ mode: LaunchMode, for target: Project? = nil) {
        guard !checkingLaunchDevice, !manager.shuttingDown, !simulatorToolBusy,
            let id = target?.id ?? store.selectedID, var project = store.projects.first(where: { $0.id == id }),
            mode.supports(device(for: project)), project.launch.mode != mode
        else { return }
        project.launch = project.launch.usingProjectDefaults(mode: mode)
        store.update(project)
    }
    init() {
        if !UserDefaults.standard.bool(forKey: "attachedPanelBehaviorV2") {
            UserDefaults.standard.set(true, forKey: "attachedPanelBehaviorV2")
            UserDefaults.standard.set(false, forKey: "freePanel")
            UserDefaults.standard.removeObject(forKey: "panelOffsetX")
            UserDefaults.standard.removeObject(forKey: "panelOffsetY")
        }
        manager = SessionManager(simulators: simulators)
        for notification in [L10n.didChange, NSLocale.currentLocaleDidChangeNotification] {
            NotificationCenter.default.publisher(for: notification)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    self.language = L10n.language
                    self.languageRevision += 1
                    self.tracker.refresh()
                    self.languageDidChange()
                }.store(in: &subscriptions)
        }
        store.$projects.map { $0.map(\.path) }.removeDuplicates()
            .sink { [weak self] in self?.loadProjectIcons($0) }.store(in: &subscriptions)
        for publisher in [
            store.objectWillChange.eraseToAnyPublisher(), simulators.objectWillChange.eraseToAnyPublisher(),
            tracker.objectWillChange.eraseToAnyPublisher(), manager.objectWillChange.eraseToAnyPublisher(),
            background.objectWillChange.eraseToAnyPublisher(),
        ] {
            publisher.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        }
        Task { await refreshDevices() }
    }
    func select(_ project: Project) {
        guard selectProject(project) else { return }
        Task { await refreshDevices() }
    }
    func openProject(replacing: UUID? = nil) {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.prompt = L10n.text("Open Project")
        picker.message = L10n.text("Select a Flutter project folder.")
        picker.begin { [weak self] response in
            guard response == .OK, let url = picker.url else { return }
            MainActor.assumeIsolated { self?.openProject(at: url, replacing: replacing) }
        }
    }
    private func openProject(at url: URL, replacing: UUID?) {
        // The user can start a session or remove the entry while the folder picker is open.
        if let replacing {
            guard store.projects.contains(where: { $0.id == replacing }) else { return }
            guard !manager.hasActiveSessions(for: replacing), !simulatorToolBusy, !checkingLaunchDevice,
                !manager.shuttingDown
            else {
                message = L10n.text("Wait for the Flutter operation to finish, then try again.")
                return
            }
        }
        do {
            try store.open(url, replacing: replacing)
            Task { await refreshDevices() }
        } catch { message = error.localizedDescription }
    }
    func chooseSDK(_ completion: @escaping (String) -> Void) {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.showsHiddenFiles = true
        picker.message = L10n.text(
            "Select the Flutter SDK (the folder containing bin/flutter). For FVM, select .fvm/flutter_sdk or a specific version folder."
        )
        picker.begin { response in
            if response == .OK, let url = picker.url { MainActor.assumeIsolated { completion(url.path) } }
        }
    }
    var canRunOrRerun: Bool {
        guard !checkingLaunchDevice, !manager.shuttingDown, !simulatorToolBusy else { return false }
        if let key = selectedSessionKey,
            manager.rerunningIDs.contains(key) || manager.foregroundIDs.contains(key)
        {
            return false
        }
        return selectedSession.map { $0.canRun || $0.canRerun } ?? true
    }
    func smartRun(_ project: Project, device: SimulatorDevice? = nil) {
        let switched = store.selectedID != project.id
        guard selectProject(project) else { return }
        if let device { setTarget(device) }
        launch(smart: true, refresh: switched, foreground: false)
    }
    func reloadTargets(for project: Project) -> [FlutterSession] {
        guard !manager.shuttingDown, !simulatorToolBusy, !checkingLaunchDevice else { return [] }
        var targets: [FlutterSession] = []
        for (key, session) in manager.sessions where key.projectID == project.id && session.canRestart {
            guard !manager.rerunningIDs.contains(key), !manager.foregroundIDs.contains(key) else { return [] }
            if session.appID != nil { targets.append(session) }
        }
        return targets
    }
    func reloadAll(_ project: Project) {
        for session in reloadTargets(for: project) { session.restart(full: false) }
    }
    func smartRun() { launch(smart: true) }
    func run() { launch(smart: false) }
    private func launch(smart: Bool, refresh: Bool = false, foreground: Bool = true) {
        guard canRunOrRerun else { return }
        guard let selectedProject = store.selected else {
            openProject()
            return
        }
        message = nil
        // A live debug connection already identifies the device. Keep the picker in front.
        if smart, let session = selectedSession, session.canRestart,
            let device = session.device, selectedProject.deviceID == device.id,
            selectedProject.launch == session.launchProject?.launch,
            let key = selectedSessionKey
        {
            if foreground, device.isIOSSimulator {
                let launchID = session.launchID
                Task {
                    await manager.foreground(key)
                    guard selectedSessionKey == key, session.launchID == launchID, session.canRestart,
                        store.selected?.launch == selectedProject.launch,
                        canRunOrRerun
                    else { return }
                    manager.smartRun(project: selectedProject, device: device, globalSDK: globalSDK)
                }
            } else {
                manager.smartRun(project: selectedProject, device: device, globalSDK: globalSDK)
            }
            return
        }
        let launchID = selectedSession?.launchID
        let sdk = globalSDK
        let updating = selectedSession?.canRerun == true
        checkingLaunchDevice = true
        Task {
            defer { checkingLaunchDevice = false }
            if refresh || simulators.refreshing
                || selectedDevice.map({ !simulators.currentDeviceIDs.contains($0.id) }) != false
            {
                await refreshDevices()
            }
            guard var project = store.selected, project.id == selectedProject.id,
                project.deviceID == selectedProject.deviceID, project.path == selectedProject.path,
                project.launch == selectedProject.launch, project.sdkPath == selectedProject.sdkPath,
                sdk == globalSDK, !simulatorToolBusy, !manager.shuttingDown
            else { return }
            let currentDevices = simulators.devices.filter { simulators.currentDeviceIDs.contains($0.id) }
            if let id = project.deviceID, !currentDevices.contains(where: { $0.id == id }) {
                message = L10n.text(
                    "The saved device is unavailable. Reconnect it or select another device on the project tile.")
                if let error = simulators.error { message = (message ?? "") + "\n\n" + error }
                return
            }
            let device =
                currentDevices.first { $0.id == project.deviceID }
                ?? AutomaticDeviceSelection.device(from: currentDevices)
            guard let device else {
                message = L10n.text(
                    "Select a connected device or a running emulator in the device menu."
                )
                if let error = simulators.error { message = (message ?? "") + "\n\n" + error }
                return
            }
            // Stop or another launch during discovery supersedes the pending command.
            let key = SessionKey(projectID: project.id, deviceID: device.id)
            let current = manager.sessions[key]
            if updating {
                guard current?.launchID == launchID, current?.canRerun == true else { return }
            } else if current?.canRun == false {
                return
            }
            // Keep an automatic launch selected even if device discovery changes order.
            project.deviceID = device.id
            project.deviceIsPhysical = device.isPhysical
            project.devicePlatform = device.targetPlatform
            project.launch = project.launch.usingProjectDefaults()
            store.update(project)
            if smart {
                manager.smartRun(project: project, device: device, globalSDK: globalSDK)
            } else if manager.sessions[key]?.canRerun == true {
                manager.rerun(project: project, device: device, globalSDK: globalSDK)
            } else {
                manager.run(project: project, device: device, globalSDK: globalSDK)
            }
        }
    }
    var canOpenDevTools: Bool { selectedSession?.canOpenDevTools == true }
    func openDevTools() {
        guard let session = selectedSession, session.canOpenDevTools, let url = session.devToolsURL else { return }
        if !NSWorkspace.shared.open(url) { message = L10n.text("Could not open DevTools in the browser.") }
    }
    func restart(full: Bool) {
        guard let key = selectedSessionKey, let session = selectedSession, session.canRestart,
            !checkingLaunchDevice, !manager.shuttingDown, !manager.foregroundIDs.contains(key)
        else { return }
        let launchID = session.launchID
        Task {
            await manager.foreground(key)
            guard session.launchID == launchID, !manager.shuttingDown else { return }
            session.restart(full: full)
        }
    }
    func openProjectFolder(_ project: Project) {
        guard NSWorkspace.shared.open(URL(fileURLWithPath: project.path, isDirectory: true)) else {
            simulatorToolProjectID = project.id
            simulatorToolResult = L10n.text("Could not open the project folder. Check its location in settings.")
            return
        }
    }
    enum ProjectAction { case dataFolder, resetPermissions }
    var canClearSavedProjects: Bool {
        !store.projects.isEmpty && !manager.hasActiveSessions && !simulatorToolBusy && !manager.shuttingDown
    }
    func removeSavedProject(_ projectID: UUID) {
        guard !manager.hasActiveSessions(for: projectID), !simulatorToolBusy, !manager.shuttingDown else { return }
        store.remove(projectID)
        manager.removeInactiveSessions(for: projectID)
    }
    func clearSavedProjects() {
        guard canClearSavedProjects else { return }
        store.clearSavedProjects()
        for id in Array(manager.sessions.keys) { manager.removeInactiveSession(id) }
    }
    func dismissToolResult() { simulatorToolResult = nil }
    func openProjectDataFolder(_ projectID: UUID) { projectAction(.dataFolder, projectID: projectID) }
    func resetProjectPermissions(_ projectID: UUID) { projectAction(.resetPermissions, projectID: projectID) }
    private func projectAction(_ action: ProjectAction, projectID: UUID) {
        guard !simulatorToolBusy, let project = store.projects.first(where: { $0.id == projectID }) else { return }
        let session = session(for: project)
        let active = session?.hasWork == true
        let deviceID = device(for: project)?.id
        let launchProject = active ? session?.launchProject ?? project : project
        let knownBundle = active ? session?.bundleID : nil
        simulatorToolProjectID = project.id
        simulatorToolResult = nil
        guard let deviceID else {
            simulatorToolResult = L10n.text("Select an iOS Simulator for this project in settings.")
            return
        }
        if case .resetPermissions = action, active {
            simulatorToolResult = L10n.text("Press Stop for this app before resetting permissions.")
            return
        }
        guard !active || session?.state == .running else {
            simulatorToolResult = L10n.text("Wait for the Flutter operation to finish, then try again.")
            return
        }
        simulatorToolBusy = true
        Task {
            defer { simulatorToolBusy = false }
            do {
                let device = try await simulators.currentSimulator(id: deviceID)
                let bundle: String
                if let knownBundle {
                    bundle = knownBundle
                } else {
                    bundle = try await simulators.bundleIdentifier(launchProject, device: device)
                }
                switch action {
                case .dataFolder:
                    let url = try await simulators.dataContainer(bundleID: bundle, device: device)
                    _ = try await NSWorkspace.shared.open(
                        [url],
                        withApplicationAt: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"),
                        configuration: NSWorkspace.OpenConfiguration())
                    simulatorToolResult = L10n.text("Data folder opened in Finder.")
                case .resetPermissions:
                    let key = SessionKey(projectID: project.id, deviceID: device.id)
                    guard manager.sessions[key]?.hasWork != true,
                        manager.conflictingProject(bundleID: bundle, deviceID: device.id, excluding: project.id) == nil
                    else {
                        throw SimFlutDockError.message(
                            L10n.text("Press Stop for the app on this simulator before resetting permissions."))
                    }
                    try await simulators.resetPermissions(bundleID: bundle, device: device)
                    simulatorToolResult = L10n.text("Permissions reset. The app will request access again when needed.")
                }
            } catch { simulatorToolResult = error.localizedDescription }
        }
    }
    enum SimulatorAction { case link(String) }
    func simulatorAction(_ action: SimulatorAction) {
        guard !simulatorToolBusy, let project = store.selected else { return }
        simulatorToolProjectID = project.id
        simulatorToolResult = nil
        guard let device = simulatorToolDevice, device.isIOSSimulator, device.state == "Booted" else {
            simulatorToolResult = L10n.text("Select a running iOS Simulator in project settings.")
            return
        }
        guard selectedSession?.state.isBusy != true else { return }
        simulatorToolBusy = true
        Task {
            defer { simulatorToolBusy = false }
            do {
                switch action {
                case .link(let url):
                    try await simulators.openDeepLink(url, device: device)
                    simulatorToolResult = L10n.text("Link opened on {0}.", "\(device.name)")
                }
            } catch { simulatorToolResult = error.localizedDescription }
        }
    }
    func checkTools() {
        guard !checkingTools else { return }
        checkingTools = true
        Task {
            defer { checkingTools = false }
            do {
                let project =
                    store.selected ?? Project(name: "SDK", path: FileManager.default.homeDirectoryForCurrentUser.path)
                let sdk = try FlutterSDKResolver.resolve(project: project, global: globalSDK)
                let result = try await FlutterSDKResolver.check(sdk)
                message = L10n.text("Flutter and Xcode are available.\n{0}\n{1}", "\(sdk)", "\(result)")
            } catch { message = error.localizedDescription }
            await refreshDevices()
        }
    }
}
