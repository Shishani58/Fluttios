import XCTest

@testable import SimFlutDockCore

final class SmartRunTests: XCTestCase {
    let device = SimulatorDevice(udid: "D", name: "Test", state: "Booted")

    func testPlatformInputsAndGeneratedFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = Project(name: "App", path: root.path)
        let mac = SimulatorDevice(udid: "M", name: "Mac", state: "Available", targetPlatform: "darwin")
        let android = SimulatorDevice(udid: "A", name: "Pixel", state: "Available", targetPlatform: "android-arm64")
        func write(_ path: String, _ contents: String = "") throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url, atomically: true, encoding: .utf8)
        }
        func inputs(_ target: SimulatorDevice) -> BuildInputs? { BuildInputs(project: project, device: target) }
        try write("pubspec.yaml", "name: example")
        let iosBefore = inputs(device)
        let androidBefore = inputs(android)
        let macBefore = inputs(mac)
        try write("lib/main.dart")
        try write("ios/Pods/Plugin/Test.swift")
        try write("ios/Flutter/Generated.xcconfig")
        try write("ios/Runner/GeneratedPluginRegistrant.m")
        try write("ios/README.md")
        try write("ios/Runner.xcodeproj/xcuserdata/developer.xcuserdatad/UserInterfaceState.xcuserstate")
        try write("android/local.properties")
        try write("pubspec.yaml", "name: example")
        try write(".flutter-plugins-dependencies", #"{"date_created":"today","plugins":{"ios":[]}}"#)
        XCTAssertEqual(inputs(device), iosBefore)
        XCTAssertEqual(inputs(android), androidBefore)
        try write("android/app/src/MainActivity.kt")
        try write("macos/Runner/AppDelegate.swift")
        XCTAssertNotEqual(inputs(mac), macBefore)
        XCTAssertNotEqual(inputs(android), androidBefore)
        XCTAssertEqual(inputs(device), iosBefore)
        let source = root.appendingPathComponent("ios/Runner/AppDelegate.swift")
        try write("ios/Runner/AppDelegate.swift", "let value = 1")
        let iosWithSource = inputs(device)
        XCTAssertNotEqual(iosWithSource, iosBefore)
        let originalDate = try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: source.path)
        XCTAssertEqual(inputs(device), iosWithSource)
        try write("ios/Runner/AppDelegate.swift", "let value = 2")
        try FileManager.default.setAttributes(
            [.modificationDate: try XCTUnwrap(originalDate)], ofItemAtPath: source.path)
        XCTAssertNotEqual(inputs(device), iosWithSource)
        try FileManager.default.removeItem(at: source)
        XCTAssertEqual(inputs(device), iosBefore)
        try write(".flutter-plugins-dependencies", #"{"plugins":{"ios":[{"name":"new","path":"new/"}]}}"#)
        XCTAssertNotEqual(inputs(device), iosBefore)
        let withPlugin = inputs(device)
        try write(".flutter-plugins-dependencies", #"{"plugins":{"ios":[{"path":"new/","name":"new"}]}}"#)
        XCTAssertEqual(inputs(device), withPlugin)
        try write(
            ".flutter-plugins-dependencies",
            #"{"plugins":{"ios":[{"path":"new/","name":"new","native_build":true}]}}"#)
        let nativePlugin = try XCTUnwrap(inputs(device))
        XCTAssertNotEqual(nativePlugin, withPlugin)
        try write("pubspec.lock")
        XCTAssertNotEqual(inputs(device), nativePlugin)
    }

    @MainActor func testEscalationAndManualControl() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("flutter").resolvingSymlinksInPath()
        try """
        #!/usr/bin/python3
        import json, sys
        def send(msg): print(json.dumps([msg]), flush=True)
        send({"event":"app.start","params":{"appId":"app"}})
        send({"event":"app.started"})
        for line in sys.stdin:
            command=json.loads(line)[0]
            if command["method"] == "app.stop":
                break
            full=command["params"]["fullRestart"]
            message=open("restart" if full else "reload").read()
            send({"event":"app.log","params":{"appId":"app","log":"restart" if full else "reload"}})
            code=int(open("code").read()) if message else 0
            send({"id":command["id"],"result":{"code":code,"message":message}})
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        var project = Project(name: "Test", path: root.path)
        project.sdkPath = script.path
        let spec = "name: example\ndependencies:\n  flutter:\n    sdk: flutter\n"
        try spec.write(to: root.appendingPathComponent("pubspec.yaml"), atomically: true, encoding: .utf8)
        let pluginFile = root.appendingPathComponent(".flutter-plugins-dependencies")
        let plugins = #"{"plugins":{"ios":[{"name":"plugin","path":"plugin/"}]}}"#
        try plugins.write(to: pluginFile, atomically: true, encoding: .utf8)
        let manager = SessionManager(simulators: SimulatorService())
        let session = manager.session(for: project.id, deviceID: device.id)
        try session.start(
            executable: script.path, project: project, device: device, bundleID: "test", captureDartConsole: false)
        defer { session.stop() }
        func waitUntilRunning() async throws {
            let deadline = Date().addingTimeInterval(5)
            while session.state != .running {
                guard Date() < deadline else { throw SimFlutDockError.timeout("Smart Run") }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        func setup(_ reload: String, _ restart: String = "", code: Int = 1) throws {
            session.clearLogs()
            try String(code).write(to: root.appendingPathComponent("code"), atomically: true, encoding: .utf8)
            try reload.write(to: root.appendingPathComponent("reload"), atomically: true, encoding: .utf8)
            try restart.write(to: root.appendingPathComponent("restart"), atomically: true, encoding: .utf8)
        }
        func commands() -> [String] {
            session.logs.map(\.text).filter { ["reload", "restart"].contains($0) }
        }
        try await waitUntilRunning()
        try setup("")
        manager.smartRun(project: project, device: device, globalSDK: nil)
        manager.smartRun(project: project, device: device, globalSDK: nil)
        try await waitUntilRunning()
        XCTAssertEqual(commands(), ["reload"])
        let rejection = "Reload rejected: Try performing a hot restart instead."
        try setup(rejection)
        session.restart(full: false)
        try await waitUntilRunning()
        XCTAssertEqual(commands(), ["reload"])
        XCTAssertEqual(session.error, rejection)
        try setup(rejection)
        manager.smartRun(project: project, device: device, globalSDK: nil)
        try await waitUntilRunning()
        XCTAssertEqual(commands(), ["reload", "restart"])
        XCTAssertNil(session.error)
        for message in [
            "DevFS synchronization failed", "Compilation failed", "Unknown error", "hotRestart not supported",
        ] {
            try setup(message)
            session.smartRestart { XCTFail("Unexpected Rerun") }
            try await waitUntilRunning()
            XCTAssertEqual(commands(), ["reload"])
            XCTAssertEqual(session.error, message)
        }
        try setup("No Dart isolates found", code: 99)
        session.smartRestart { XCTFail("Unexpected Rerun") }
        try await waitUntilRunning()
        XCTAssertEqual(session.error, "No Dart isolates found")
        for message in ["DevFS synchronization failed", "hot restart failed to complete: Compilation failed"] {
            try setup(rejection, message)
            session.smartRestart { XCTFail("Unexpected Rerun") }
            try await waitUntilRunning()
            XCTAssertEqual(session.error, message)
        }
        try setup("")
        try "{".write(to: pluginFile, atomically: true, encoding: .utf8)
        session.smartRestart { XCTFail("Incomplete plugin metadata must not stop a running app") }
        try await waitUntilRunning()
        XCTAssertEqual(commands(), ["reload"])
        try plugins.write(to: pluginFile, atomically: true, encoding: .utf8)
        try setup(rejection, "hotRestart not supported")
        var reruns = 0
        session.smartRestart { reruns += 1 }
        try await waitUntilRunning()
        XCTAssertEqual(commands(), ["reload", "restart"])
        XCTAssertEqual(reruns, 1)
        try setup("Application isolate not found", code: 2)
        session.smartRestart { reruns += 1 }
        try await waitUntilRunning()
        XCTAssertEqual(commands(), ["reload"])
        XCTAssertEqual(reruns, 2)
        try setup("")
        try (spec + "  provider: any\n").write(
            to: root.appendingPathComponent("pubspec.yaml"), atomically: true, encoding: .utf8)
        session.smartRestart { reruns += 1 }
        try await waitUntilRunning()
        XCTAssertEqual(commands(), [])
        XCTAssertEqual(reruns, 3)
        await manager.waitForStop()
    }
}
