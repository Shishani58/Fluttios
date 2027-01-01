import Combine
import Darwin
import Foundation

@MainActor public final class FlutterSession: ObservableObject, Identifiable {
    public let id = UUID()
    public let projectID: UUID
    @Published public private(set) var state: SessionState = .ready
    // Not @Published: observers redraw the whole log, and redrawing per line stalls the
    // main actor long enough for Dart VM replies queued behind the output to time out.
    public private(set) var logs: [LogEntry] = []
    private var logNotice: Task<Void, Never>?
    // Bound retained text as well as row count, including unusually long Unicode logs.
    static let logByteLimit = 2 * 1_024 * 1_024
    private var logBytes = 0
    @Published public private(set) var error: String?
    @Published public private(set) var appID: String?
    @Published public private(set) var isAlive = false
    @Published public private(set) var preparing = false
    @Published public private(set) var progressMessage: String?
    @Published public private(set) var devToolsURL: URL?
    public private(set) var flutterVersion: String?
    private var progressOperations: [(id: String, message: String)] = []
    private var progressFallback: String?
    public private(set) var device: SimulatorDevice?
    public private(set) var bundleID: String?
    public private(set) var launchProject: Project?
    private var process: Process?
    private static var sessionHelper: URL {
        let bundle = Bundle(for: FlutterSession.self)
        if bundle.bundleURL.pathExtension == "app" {
            return bundle.bundleURL.appendingPathComponent(
                "Contents/Library/LoginItems/SimFlutDockHelper.app/Contents/MacOS/SimFlutDockHelper")
        }
        // SwiftPM places the standalone binaries and XCTest bundle side by side.
        let product =
            bundle.bundleURL.pathExtension == "xctest"
            ? bundle.bundleURL : URL(fileURLWithPath: CommandLine.arguments[0])
        return product.deletingLastPathComponent().appendingPathComponent("SimFlutDockHelper")
    }
    private var ownedProcessGroup: Int32?
    private var input: FileHandle?
    private var stdout: Pipe?, stderr: Pipe?
    private var parser = MachineParser(), errorParser = MachineParser()
    private var dartConsole: DartConsole?
    private var consoleTask: Task<Void, Never>?
    private var dartOut = MachineParser(), dartErr = MachineParser()
    private var scopedConsole = false
    private var consoleReady = false
    private var flutterStarted = false
    private var launchFailureReason: String?
    private var client: MachineClient?
    private var operation: Task<Void, Never>?
    private var smartFallback: (() -> Void)?
    private var escalation: Task<Void, Never>?
    private var startTimeout: Task<Void, Never>?
    private var intentionalStop = false
    private var generation = UUID()
    /// Identifies this launch, including preparation, independently of the reusable session.
    public var launchID: UUID { generation }
    public var canRun: Bool { !isAlive && !preparing && state != .stopping }
    public var canRerun: Bool { isAlive && [.running, .error, .disconnected].contains(state) }
    public var canStop: Bool {
        (isAlive || preparing) && state != .stopping
    }
    public var hasWork: Bool { isAlive || preparing || state == .stopping }
    public var canRestart: Bool { state.canRestart && launchProject?.launch.mode == .debug }
    public init(projectID: UUID) { self.projectID = projectID }
    public func mainIsolateHeapBytes() async -> Int64? {
        guard state == .running, consoleReady, let console = dartConsole else { return nil }
        let currentGeneration = generation
        let bytes = try? await console.mainIsolateHeapBytes()
        guard generation == currentGeneration, state == .running, !Task.isCancelled else { return nil }
        return bytes
    }
    public func append(_ text: String, error: Bool = false) {
        guard !text.isEmpty else { return }
        if state == .building {
            if text.contains("INSTALL_FAILED_VERSION_DOWNGRADE") {
                launchFailureReason = L10n.text(
                    "Android rejected an older app version. Increase the project's versionCode above the installed version, then press Run."
                )
            } else if text.contains("INSTALL_FAILED_USER_RESTRICTED") {
                launchFailureReason = L10n.text(
                    "Android did not allow installation. Unlock the device and confirm the installation prompt, then press Run."
                )
            }
            if text.hasPrefix("Running Gradle task") || (text.hasPrefix("Installing ") && text.contains(".apk")) {
                updateProgressTitle(text)
            }
        }
        let entry = LogEntry(String(decoding: text.utf8.prefix(16_384), as: UTF8.self), isError: error)
        logBytes += entry.text.utf8.count
        var removed = 0
        while removed < logs.count && (logs.count - removed >= 2000 || logBytes > Self.logByteLimit) {
            logBytes -= logs[removed].text.utf8.count
            removed += 1
        }
        if removed > 0 { logs.removeFirst(removed) }
        logs.append(entry)
        announceLogs()
    }
    private func announceLogs() {
        guard logNotice == nil else { return }
        logNotice = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            self?.logNotice = nil
            self?.objectWillChange.send()
        }
    }
    public func clearLogs() {
        objectWillChange.send()
        logs.removeAll()
        logBytes = 0
    }
    public var canOpenDevTools: Bool {
        isAlive && [.running, .reloading, .restarting].contains(state) && devToolsURL != nil
    }
    public func setFlutterVersion(_ output: String) {
        let value = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
        flutterVersion = value?["flutterVersion"] as? String
    }
    public func prepare(project: Project, device: SimulatorDevice) {
        devToolsURL = nil
        flutterVersion = nil
        generation = UUID()
        launchProject = project
        self.device = device
        preparing = true
        intentionalStop = false
        state = .booting
        error = nil
        launchFailureReason = nil
        bundleID = nil
        resetProgress(L10n.text("Checking project"))
    }
    public func setPreparationStage(_ message: String) {
        guard preparing, state != .stopping else { return }
        resetProgress(message)
    }
    private func resetProgress(_ message: String? = nil) {
        progressOperations.removeAll()
        progressFallback = message
        progressMessage = message
    }
    private func handleProgress(_ params: [String: Any]) {
        let message = params["message"] as? String
        if let message, !message.isEmpty, params["finished"] as? Bool != true { append(message) }
        guard state.isBusy, state != .stopping,
            let id = params["id"] as? String
        else { return }
        if params["finished"] as? Bool == true {
            progressOperations.removeAll { $0.id == id }
        } else if let message, !message.isEmpty {
            progressOperations.removeAll { $0.id == id }
            progressOperations.append((id, message))
        }
        updateProgressTitle(progressOperations.last?.message ?? progressFallback)
    }
    private func updateProgressTitle(_ latest: String?) {
        if latest?.hasPrefix("Running Xcode build") == true {
            progressMessage = L10n.text("Building in Xcode")
        } else if latest?.hasPrefix("Running Gradle task") == true {
            progressMessage = L10n.text("Building Android app")
        } else if latest?.hasPrefix("Installing ") == true && latest?.contains(".apk") == true {
            progressMessage = L10n.text("Installing on Android device")
        } else if latest?.hasPrefix("Installing and launching") == true {
            progressMessage = L10n.text("Installing and launching")
        } else {
            progressMessage = latest
        }
    }
    public func reserve(bundleID: String) { self.bundleID = bundleID }
    public func launchFailed(_ failure: Error) {
        devToolsURL = nil
        preparing = false
        operation = nil
        resetProgress()
        if intentionalStop || failure is CancellationError {
            state = .ready
            return
        }
        state = .error
        error = failure.localizedDescription
        append(failure.localizedDescription, error: true)
    }
    public func setPreparationTask(_ task: Task<Void, Never>) { operation = task }
    public func start(
        executable: String, project: Project, device: SimulatorDevice, bundleID: String, captureDartConsole: Bool = true
    ) throws {
        guard !isAlive, state != .stopping else { throw CancellationError() }
        devToolsURL = nil
        signal(SIGPIPE, SIG_IGN)
        // Physical iOS devices can report startPaused=false. Use Flutter's own
        // log stream there, without waiting for a paused isolate or a VM port.
        let captureDartConsole = captureDartConsole && project.launch.mode == .debug && device.isIOSSimulator
        let args =
            try project.launch.validatedArguments(for: device) + ["-d", device.id]
            + (captureDartConsole ? ["--start-paused"] : [])
        scopedConsole = captureDartConsole
        consoleReady = !captureDartConsole
        flutterStarted = false
        dartOut = .init(parseMessages: false)
        dartErr = .init(parseMessages: false)
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        let stdin = Pipe()
        let generation = UUID()
        self.generation = generation
        self.process = process
        self.stdout = stdout
        self.stderr = stderr
        input = stdin.fileHandleForWriting
        self.device = device
        self.bundleID = bundleID
        launchProject = project
        parser = .init()
        errorParser = .init()
        appID = nil
        error = nil
        launchFailureReason = nil
        intentionalStop = false
        process.executableURL = Self.sessionHelper
        process.arguments = ["--run-flutter", String(getpid()), executable] + args
        process.currentDirectoryURL = URL(fileURLWithPath: project.path)
        process.environment = FlutterSDKResolver.environment(sdk: executable)
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        client = MachineClient { [weak self] data in
            guard let self, self.isAlive, let input = self.input else { throw SimFlutDockError.exited }
            try input.write(contentsOf: data)
        }
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async { [weak self] in self?.consume(data, stderr: false, generation: generation) }
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async { [weak self] in self?.consume(data, stderr: true, generation: generation) }
        }
        process.terminationHandler = { [weak self] process in
            DispatchQueue.main.async { [weak self] in
                self?.terminated(status: process.terminationStatus, generation: generation)
            }
        }
        do { try process.run() } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            client?.close(error: error)
            input = nil
            self.process = nil
            throw error
        }
        // Only keep a group that Foundation isolated for this launch. Never signal
        // the utility's own group or other Flutter sessions.
        let pid = process.processIdentifier
        ownedProcessGroup = getpgid(pid) == pid ? pid : nil
        isAlive = true
        preparing = false
        operation = nil
        state = .building
        resetProgress(L10n.text("Building and launching app"))
        append("Run: \(project.name) • \(device.name) • \(project.launch.mode.title) • \(bundleID)")
        startTimeout?.cancel()
        startTimeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 600_000_000_000) } catch { return }
            guard let self, self.generation == generation, self.state == .building else { return }
            self.error = L10n.text(
                "Flutter did not finish launching within 10 minutes. Stop the session and check the logs.")
            self.append(self.error!, error: true)
        }
    }
    private func consume(_ data: Data, stderr: Bool, generation: UUID) {
        guard self.generation == generation else { return }
        let messages = stderr ? errorParser.feed(data) : parser.feed(data)
        for message in messages { handle(message, isError: stderr) }
    }
    public func handle(_ output: MachineOutput, isError: Bool = false) {
        switch output {
        case .text(let text):
            // Flutter simulator log readers filter by executable name, which is often
            // Runner in every project. Dart console is read from the per-app VM instead.
            if scopedConsole
                && (text.hasPrefix("flutter:") || text.contains(":flutter/") || text.hasPrefix("[IMPORTANT:flutter"))
            {
                return
            }
            append(text, error: isError)
        case .message(let message):
            if client?.receive(message) == true { return }
            let params = message["params"] as? [String: Any] ?? [:]
            // A process belongs to one project. Ignore events for a different app id.
            if let incoming = params["appId"] as? String, let appID, incoming != appID { return }
            switch message["event"] as? String {
            case "app.start": appID = params["appId"] as? String
            case "app.devTools":
                guard isAlive, ![.stopping, .disconnected].contains(state),
                    let appID, params["appId"] as? String == appID
                else { return }
                devToolsURL = DevToolsLink.url(from: params["uri"] as? String)
            case "app.debugPort":
                guard scopedConsole, dartConsole == nil, let uri = params["wsUri"] as? String,
                    let url = URL(string: uri)
                else { return }
                let console = DartConsole()
                dartConsole = console
                let currentGeneration = generation
                console.onOutput = { [weak self] data, isError in
                    guard let self, self.generation == currentGeneration else { return }
                    let lines = isError ? self.dartErr.feed(data) : self.dartOut.feed(data)
                    for line in lines { if case .text(let text) = line { self.append(text, error: isError) } }
                }
                console.onDisconnect = { [weak self] error in
                    guard let self, self.generation == currentGeneration, self.isAlive, self.state != .stopping else {
                        return
                    }
                    self.error = L10n.text(
                        "Lost connection to Dart VM: {0}. Use Stop and Run.", "\(error.localizedDescription)")
                    self.append(self.error!, error: true)
                    // The Flutter command channel can still answer after the log socket closes.
                    guard self.smartFallback == nil else { return }
                    self.state = .disconnected
                    self.resetProgress()
                }
                consoleTask = Task { [weak self] in
                    do {
                        try await console.connectAndResume(url)
                        guard let self, self.generation == currentGeneration, self.state != .stopping else { return }
                        self.consoleReady = true
                        self.updateStartupState()
                    } catch {
                        guard let self, self.generation == currentGeneration, self.isAlive, self.state != .stopping
                        else { return }
                        self.state = .disconnected
                        self.error = L10n.text(
                            "Could not connect the Dart console: {0}. Use Stop and Run.",
                            "\(error.localizedDescription)")
                        self.resetProgress()
                        self.append(self.error!, error: true)
                        console.close()
                    }
                }
            case "app.started":
                flutterStarted = true
                if state == .building && !consoleReady { resetProgress(L10n.text("Connecting Dart console")) }
                updateStartupState()
            case "app.progress": handleProgress(params)
            case "app.log", "daemon.log":
                let text = params["log"] as? String ?? ""
                if scopedConsole
                    && (text.hasPrefix("flutter:") || text.contains(":flutter/")
                        || text.hasPrefix("[IMPORTANT:flutter"))
                {
                    return
                }
                append(text, error: params["error"] as? Bool ?? false)
            case "daemon.logMessage", "daemon.showMessage":
                append(params["message"] as? String ?? "", error: params["level"] as? String == "error")
            case "app.warning": append(params["warning"] as? String ?? "")
            case "app.stop":
                devToolsURL = nil
                appID = nil
                client?.close()
                startTimeout?.cancel()
                resetProgress()
                if !intentionalStop {
                    state = .disconnected
                    error = L10n.text("The app disconnected. Stop the remaining process or use Run after it exits.")
                }
                if process?.isRunning == true {
                    signalOwnedProcess(SIGTERM)
                    scheduleEscalation()
                }
            default: break
            }
        }
    }
    private func updateStartupState() {
        if flutterStarted && consoleReady && state == .building {
            startTimeout?.cancel()
            state = .running
            resetProgress()
            launchFailureReason = nil
        }
    }
    @discardableResult public func restart(full: Bool) -> Task<Void, Never>? {
        restart(full: full, rerun: nil)
    }

    func smartRestart(rerun: @escaping () -> Void) {
        _ = restart(full: false, rerun: rerun)
    }

    func reportUpdateFailure(_ failure: Error) {
        error = failure.localizedDescription
        append(failure.localizedDescription, error: true)
    }

    private func restart(full: Bool, rerun: (() -> Void)?) -> Task<Void, Never>? {
        guard canRestart, let appID, let client else { return nil }
        smartFallback = rerun
        state = full ? .restarting : .reloading
        error = nil
        let generation = generation
        resetProgress(state.title)
        operation = Task { [weak self] in
            guard let self else { return }
            var expectedState = full ? SessionState.restarting : .reloading
            @MainActor func current() -> Bool {
                self.generation == generation && self.isAlive && self.state == expectedState
            }
            while current() {
                let restarting = expectedState == .restarting
                do {
                    let response = try await client.request(
                        "app.restart",
                        params: [
                            "appId": appID, "fullRestart": restarting, "pause": false,
                            "reason": "manual", "debounce": false,
                        ], timeout: rerun == nil ? 90 : (restarting ? 30 : 15))
                    guard current() else { return }
                    let result = response["result"] as? [String: Any]
                    guard result?["code"] as? Int == 0 else {
                        let message = result?["message"] as? String ?? L10n.text("Flutter could not update the app.")
                        throw SimFlutDockError.message(message)
                    }
                    if restarting { try await self.dartConsole?.resumePausedIsolates() }
                    guard current() else { return }
                    if let failure = self.error { throw SimFlutDockError.message(failure) }
                    self.smartFallback = nil
                    self.state = .running
                    self.resetProgress()
                    self.append(restarting ? L10n.text("Hot restart completed.") : L10n.text("Hot reload completed."))
                    break
                } catch {
                    guard current() else { return }
                    guard let rerun, !Task.isCancelled, !(error is CancellationError) else {
                        if case SimFlutDockError.timeout = error { self.state = .disconnected } else { self.state = .running }
                        self.reportUpdateFailure(error)
                        self.resetProgress()
                        break
                    }
                    if !restarting {
                        self.append(L10n.text("Hot Reload failed ({0}). Trying Hot Restart.", error.localizedDescription))
                        expectedState = .restarting
                        self.state = expectedState
                        self.resetProgress(expectedState.title)
                        continue
                    }
                    self.append(L10n.text("Hot Restart failed ({0}). Trying Rerun.", error.localizedDescription))
                    self.smartFallback = nil
                    self.operation = nil
                    self.state = self.error == nil ? .running : .disconnected
                    self.resetProgress()
                    rerun()
                    return
                }
            }
            if self.generation == generation { self.operation = nil }
        }
        return operation
    }
    public func stop() {
        devToolsURL = nil
        guard hasWork, state != .stopping else { return }
        let previousOperation = operation
        let waitForCommand = state == .reloading || state == .restarting
        intentionalStop = true
        smartFallback = nil
        state = .stopping
        resetProgress(L10n.text("Stopping app"))
        if !waitForCommand { operation?.cancel() }
        operation = nil
        startTimeout?.cancel()
        consoleTask?.cancel()
        dartConsole?.close()
        if !isAlive {
            // Keep the reservation until the cancelled preparation actually unwinds.
            return
        }
        scheduleEscalation()
        let generation = generation
        operation = Task { [weak self] in
            if waitForCommand { await previousOperation?.value }
            guard let self, self.generation == generation, self.isAlive, self.state == .stopping else { return }
            if let appID = self.appID, let client = self.client {
                do { _ = try await client.request("app.stop", params: ["appId": appID], timeout: 8) } catch {
                    if self.generation == generation, self.isAlive, self.appID != nil {
                        self.append(error.localizedDescription, error: true)
                    }
                }
            } else if self.process?.isRunning == true {
                self.signalOwnedProcess(SIGTERM)
            }
        }
    }
    private func scheduleEscalation() {
        // A late or repeated app.stop must not extend the original deadline.
        guard escalation == nil else { return }
        let generation = generation
        escalation = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
            guard let self, self.generation == generation, let process = self.process, process.isRunning else { return }
            self.append(
                L10n.text("Flutter did not exit normally; terminating the process owned by this session."), error: true)
            self.signalOwnedProcess(SIGTERM)
            do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            if self.generation == generation && process.isRunning { self.signalOwnedProcess(SIGKILL) }
        }
    }
    private func signalOwnedProcess(_ signal: Int32) {
        if let group = ownedProcessGroup {
            kill(-group, signal)
        } else if let process, process.isRunning {
            kill(process.processIdentifier, signal)
        }
    }
    private func terminated(status: Int32, generation: UUID) {
        guard self.generation == generation else { return }
        let fallback = smartFallback
        smartFallback = nil
        devToolsURL = nil
        // A compiler/log reader can outlive its parent and keep hundreds of MB
        // and the output pipes alive. Reap only the group owned by this launch.
        if let group = ownedProcessGroup { kill(-group, SIGKILL) }
        ownedProcessGroup = nil
        stdout?.fileHandleForReading.readabilityHandler = nil
        stderr?.fileHandleForReading.readabilityHandler = nil
        for output in parser.finish() { handle(output) }
        for output in errorParser.finish() { handle(output, isError: true) }
        consoleTask?.cancel()
        consoleTask = nil
        dartConsole?.close()
        dartConsole = nil
        for line in dartOut.finish() { if case .text(let text) = line { append(text) } }
        for line in dartErr.finish() { if case .text(let text) = line { append(text, error: true) } }
        client?.close()
        client = nil
        input = nil
        process = nil
        stdout = nil
        stderr = nil
        operation?.cancel()
        operation = nil
        escalation?.cancel()
        escalation = nil
        startTimeout?.cancel()
        isAlive = false
        preparing = false
        appID = nil
        resetProgress()
        if intentionalStop {
            state = .ready
            error = nil
        } else {
            state = status == 0 ? .disconnected : .error
            error =
                (status != 0 ? launchFailureReason : nil)
                ?? L10n.text("Flutter exited (code {0}). Check the logs and press Run.", "\(status)")
            append(error!, error: true)
        }
        append(L10n.text("Process exited: {0}.", "\(status)"))
        // The daemon cannot accept another hot command once its process has exited.
        if !intentionalStop, let fallback {
            append(L10n.text("Hot Reload and Hot Restart are unavailable. Trying Rerun."))
            fallback()
        }
    }
}
