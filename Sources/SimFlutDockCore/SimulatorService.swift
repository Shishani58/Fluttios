import AppKit
import Combine
import Darwin
import Foundation

public struct SimulatorHostProcess {
    public let application: NSRunningApplication
    public let processIdentifier: pid_t
    public var isHidden: Bool { application.isHidden }
    public var localizedName: String? { application.localizedName }
}

public enum SimulatorHost {
    public static let bundleIDs = ["com.apple.iphonesimulator", "com.apple.dt.Devices"]
    public static var runningApplications: [NSRunningApplication] {
        bundleIDs.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
    }
    @MainActor private static var resolvedPIDs: [String: pid_t] = [:]
    @MainActor public static var runningProcesses: [SimulatorHostProcess] {
        runningApplications.flatMap { application -> [SimulatorHostProcess] in
            if application.processIdentifier > 0 {
                return [
                    SimulatorHostProcess(application: application, processIdentifier: application.processIdentifier)
                ]
            }
            // Device Hub on macOS 27 can have a valid Launch Services record
            // whose NSRunningApplication PID is -1. Resolve only its exact executable.
            guard let executable = application.executableURL?.resolvingSymlinksInPath().path else { return [] }
            if let pid = resolvedPIDs[executable], processPath(pid) == executable {
                return [SimulatorHostProcess(application: application, processIdentifier: pid)]
            }
            resolvedPIDs.removeValue(forKey: executable)
            let capacity = Int(proc_listallpids(nil, 0)) + 64
            guard capacity > 64 else { return [] }
            var pids = [pid_t](repeating: 0, count: capacity)
            let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
            guard count > 0 else { return [] }
            let matches = pids.prefix(min(Int(count), capacity)).filter { $0 > 0 && processPath($0) == executable }
            if matches.count == 1 { resolvedPIDs[executable] = matches.first }
            return matches.map { SimulatorHostProcess(application: application, processIdentifier: $0) }
        }
    }
    private static func processPath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let count = buffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        guard count > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path
    }
    public static func applicationURL(developer: String) throws -> URL {
        let classic = URL(fileURLWithPath: developer + "/Applications/Simulator.app")
        let hub = URL(fileURLWithPath: developer).deletingLastPathComponent().appendingPathComponent(
            "Applications/DeviceHub.app")
        if FileManager.default.fileExists(atPath: classic.path) { return classic }
        if FileManager.default.fileExists(atPath: hub.path) { return hub }
        throw SimFlutDockError.message(L10n.text("Simulator / Device Hub not found in the selected Xcode."))
    }
    static func deviceURL(_ deviceID: String) throws -> URL {
        guard let id = UUID(uuidString: deviceID),
            let url = URL(string: "devices://device/open?id=\(id.uuidString)")
        else { throw SimFlutDockError.message(L10n.text("Select a running iOS Simulator in project settings.")) }
        return url
    }
}

public enum SimulatorToolCommand {
    public static func arguments(device: SimulatorDevice, operation: String, value: String) throws -> [String] {
        guard device.isIOSSimulator, device.isAvailable, device.state == "Booted", !device.id.isEmpty,
            device.id != "booted"
        else {
            throw SimFlutDockError.message(L10n.text("Select a running iOS Simulator in project settings."))
        }
        if operation == "openurl" {
            return ["simctl", "openurl", device.id, try SavedDeepLink.validatedURL(value)]
        }
        guard !value.isEmpty, value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw SimFlutDockError.message(L10n.text("Could not determine the app's bundle identifier."))
        }
        switch operation {
        case "container": return ["simctl", "get_app_container", device.id, value, "data"]
        case "permissions": return ["simctl", "privacy", device.id, "reset", "all", value]
        default: throw SimFlutDockError.message(L10n.text("Unknown simulator action."))
        }
    }
}

@MainActor public final class SimulatorService: ObservableObject {
    @Published public private(set) var devices: [SimulatorDevice] = []
    @Published public private(set) var error: String?
    @Published public private(set) var refreshing = false
    public private(set) var currentDeviceIDs: Set<String> = []
    private let cacheFile: URL
    public init(cacheFile: URL? = nil) {
        self.cacheFile =
            cacheFile
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Fluttios/devices.json")
        if let data = try? Data(contentsOf: self.cacheFile),
            let cached = try? JSONDecoder().decode([SimulatorDevice].self, from: data)
        {
            devices = cached
        }
    }
    public func refresh(project: Project? = nil, globalSDK: String? = nil) async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        var simulatorDevices: [SimulatorDevice]?
        var flutterDevices: [SimulatorDevice]?
        var failures: [String] = []
        do {
            simulatorDevices = try await listSimulators()
        } catch { failures.append(L10n.text("Simulators: ") + error.localizedDescription) }
        do {
            let sdkProject =
                project
                ?? Project(name: L10n.text("Devices"), path: FileManager.default.homeDirectoryForCurrentUser.path)
            let sdk = try FlutterSDKResolver.resolve(project: sdkProject, global: globalSDK)
            let result = try await ToolRunner.run(
                sdk, ["devices", "--machine", "--device-timeout", "5"], directory: project?.path,
                environment: FlutterSDKResolver.environment(sdk: sdk), timeout: 30
            ).checked()
            flutterDevices = try SimulatorDevice.flutterDevices(from: result.stdout)
        } catch { failures.append(L10n.text("Flutter devices: ") + error.localizedDescription) }
        updateDevices(simulators: simulatorDevices, flutterDevices: flutterDevices)
        error = failures.isEmpty ? nil : failures.joined(separator: "\n")
    }
    // A failed source keeps its last list visible; only fresh discoveries can launch.
    func updateDevices(simulators: [SimulatorDevice]?, flutterDevices: [SimulatorDevice]?) {
        let freshDevices = (simulators ?? []) + (flutterDevices ?? [])
        let cachedDevices = devices.filter {
            $0.isIOSSimulator ? simulators == nil : flutterDevices == nil
        }
        var knownIDs = Set<String>()
        devices = (freshDevices + cachedDevices).filter { knownIDs.insert($0.id).inserted }
            .sorted { $0.name < $1.name }
        currentDeviceIDs = Set(freshDevices.map(\.id))
        // This cache is disposable; discovery remains usable if writing it fails.
        try? FileManager.default.createDirectory(
            at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(devices) { try? data.write(to: cacheFile, options: .atomic) }
    }
    public func boot(_ device: SimulatorDevice) async throws {
        guard device.isIOSSimulator else { return }
        if device.state != "Booted" {
            let result = try await ToolRunner.run("/usr/bin/xcrun", ["simctl", "boot", device.id], timeout: 30)
            if result.status != 0 && !result.text.contains("current state: Booted") { _ = try result.checked() }
        }
        _ = try await ToolRunner.run("/usr/bin/xcrun", ["simctl", "bootstatus", device.id, "-b"], timeout: 180)
            .checked()
        try await showSimulator(device.id)
    }
    private func showSimulator(_ deviceID: String) async throws {
        guard let developer = FlutterSDKResolver.developerDirectory() else {
            throw SimFlutDockError.message(L10n.text("Install the full version of Xcode."))
        }
        let simulatorURL = try SimulatorHost.applicationURL(developer: developer)
        let config = NSWorkspace.OpenConfiguration()
        if simulatorURL.lastPathComponent == "Simulator.app" {
            config.arguments = ["-CurrentDeviceUDID", deviceID]
            try await NSWorkspace.shared.openApplication(at: simulatorURL, configuration: config)
        } else {
            // Xcode 27 hosts individual simulator windows in Device Hub. Opening the
            // application itself brings up the device manager instead.
            _ = try await NSWorkspace.shared.open(
                [SimulatorHost.deviceURL(deviceID)], withApplicationAt: simulatorURL, configuration: config)
        }
    }
    public func foreground(deviceID: String, bundleID: String) async throws {
        // A booted simulator can be running without a visible display.
        try await showSimulator(deviceID)
        // simctl launch (without --terminate-running-process) foregrounds the existing app.
        _ = try await ToolRunner.run("/usr/bin/xcrun", ["simctl", "launch", deviceID, bundleID], timeout: 20).checked()
    }
    private func listSimulators(bootedOnly: Bool = false) async throws -> [SimulatorDevice] {
        let result = try await ToolRunner.run(
            "/usr/bin/xcrun", ["simctl", "list", "devices", bootedOnly ? "booted" : "available", "--json"], timeout: 20
        ).checked()
        struct List: Decodable { let devices: [String: [SimulatorDevice]] }
        let list = try JSONDecoder().decode(List.self, from: result.stdout)
        return list.devices.flatMap { runtime, values in
            values.filter { $0.isAvailable && runtime.contains("iOS") }.map { device in
                var device = device
                device.runtime = runtime.components(separatedBy: ".").last?.replacingOccurrences(of: "-", with: " ")
                return device
            }
        }.sorted { $0.name < $1.name }
    }
    public func currentSimulator(id: String) async throws -> SimulatorDevice {
        guard let device = try await listSimulators().first(where: { $0.id == id }) else {
            throw SimFlutDockError.message(
                L10n.text("The project's simulator is unavailable. Select an iOS Simulator in project settings."))
        }
        return device
    }
    func runningSimulators(bundleID: String, preferredID: String?) async throws -> [SimulatorDevice] {
        let devices = try await listSimulators(bootedOnly: true)
        return try await runningSimulators(bundleID: bundleID, on: devices, preferredID: preferredID)
    }
    private func runningSimulators(bundleID: String, on devices: [SimulatorDevice], preferredID: String?) async throws
        -> [SimulatorDevice]
    {
        try await Self.runningSimulators(bundleID: bundleID, on: devices, preferredID: preferredID) { id in
            let result = try await ToolRunner.run(
                "/usr/bin/xcrun", ["simctl", "spawn", id, "launchctl", "list"],
                timeout: id == preferredID || devices.count == 1 ? 15 : 4
            ).checked()
            return String(decoding: result.stdout, as: UTF8.self)
        }
    }
    nonisolated static func runningSimulators(
        bundleID: String, on devices: [SimulatorDevice], preferredID: String? = nil,
        processList: @escaping @Sendable (String) async throws -> String
    ) async throws -> [SimulatorDevice] {
        guard !bundleID.isEmpty, !bundleID.contains("[") else {
            throw SimFlutDockError.message(L10n.text("Could not determine the app's bundle identifier."))
        }
        let booted = devices.filter { $0.isIOSSimulator && $0.isAvailable && $0.state == "Booted" }
        let prefix = "UIKitApplication:\(bundleID)["
        var matches = Set<String>()
        var incomplete = false
        // A slow or shutting-down simulator must not veto an exact live match on another one.
        let limit = 4
        for start in stride(from: 0, to: booted.count, by: limit) {
            try Task.checkCancellation()
            await withTaskGroup(of: (String, Bool?).self) { group in
                for device in booted.dropFirst(start).prefix(limit) {
                    group.addTask {
                        guard let output = try? await processList(device.id) else { return (device.id, nil) }
                        let lines = output.split(whereSeparator: \.isNewline)
                        guard lines.first?.split(whereSeparator: \.isWhitespace) == ["PID", "Status", "Label"] else {
                            return (device.id, nil)
                        }
                        let running = lines.dropFirst().contains { line in
                            let fields = line.split(whereSeparator: \.isWhitespace)
                            return fields.count == 3 && (Int32(fields[0]) ?? 0) > 0
                                && fields[2].hasPrefix(prefix) && fields[2].hasSuffix("]")
                        }
                        return (device.id, running)
                    }
                }
                for await (id, running) in group {
                    guard let running else {
                        incomplete = true
                        continue
                    }
                    if running {
                        matches.insert(id)
                        if id == preferredID { group.cancelAll() }
                    }
                }
            }
            try Task.checkCancellation()
            if let preferredID, matches.contains(preferredID) {
                return booted.filter { $0.id == preferredID }
            }
        }
        if incomplete && matches.isEmpty {
            throw SimFlutDockError.message(L10n.text("Could not read the simulator’s running apps."))
        }
        return booted.filter { matches.contains($0.id) }
    }
    public func openDeepLink(_ url: String, device: SimulatorDevice) async throws {
        let args = try SimulatorToolCommand.arguments(device: device, operation: "openurl", value: url)
        _ = try await ToolRunner.run("/usr/bin/xcrun", args, timeout: 20).checked()
        try await showSimulator(device.id)
    }
    public func dataContainer(bundleID: String, device: SimulatorDevice) async throws -> URL {
        let args = try SimulatorToolCommand.arguments(device: device, operation: "container", value: bundleID)
        let result = try await ToolRunner.run("/usr/bin/xcrun", args, timeout: 20).checked()
        let path = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        var directory: ObjCBool = false
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &directory),
            directory.boolValue
        else {
            throw SimFlutDockError.message(
                L10n.text("Data folder unavailable. Install the app on the selected simulator using Run."))
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
    public func resetPermissions(bundleID: String, device: SimulatorDevice) async throws {
        let args = try SimulatorToolCommand.arguments(device: device, operation: "permissions", value: bundleID)
        // Verify this application is installed before resetting its permissions.
        _ = try await dataContainer(bundleID: bundleID, device: device)
        // Apps started outside SimFlutDock have no managed session to check.
        let running = try await runningSimulators(bundleID: bundleID, on: [device], preferredID: device.id)
        guard running.isEmpty else {
            throw SimFlutDockError.message(L10n.text("Close the app on {0} before resetting permissions.", device.name))
        }
        _ = try await ToolRunner.run("/usr/bin/xcrun", args, timeout: 20).checked()
    }
    public func bundleIdentifier(_ project: Project, device: SimulatorDevice? = nil) async throws -> String {
        if let device, device.targetPlatform != "ios" {
            return URL(fileURLWithPath: project.path).resolvingSymlinksInPath().path
        }
        let args = [
            "xcodebuild", "-project", "ios/Runner.xcodeproj", "-scheme", project.launch.scheme,
            "-configuration", project.launch.buildConfiguration, "-sdk",
            device?.isPhysical == true ? "iphoneos" : "iphonesimulator", "-showBuildSettings", "-json",
        ]
        let result = try await ToolRunner.run("/usr/bin/xcrun", args, directory: project.path, timeout: 90).checked()
        guard let rows = try JSONSerialization.jsonObject(with: result.stdout) as? [[String: Any]] else {
            throw SimFlutDockError.message(L10n.text("Xcode did not return project settings."))
        }
        let ids = Set(
            rows.compactMap { row -> String? in
                guard let settings = row["buildSettings"] as? [String: Any],
                    settings["PRODUCT_TYPE"] as? String == "com.apple.product-type.application"
                else { return nil }
                return settings["PRODUCT_BUNDLE_IDENTIFIER"] as? String
            })
        guard ids.count == 1, let id = ids.first, !id.isEmpty, !id.contains("$("), !id.contains(" ") else {
            throw SimFlutDockError.message(
                L10n.text(
                    "Could not determine a unique bundle identifier. Check the scheme and Xcode configuration in project settings."
                ))
        }
        return id
    }
}
