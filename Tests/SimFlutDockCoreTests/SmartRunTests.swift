import XCTest

@testable import SimFlutDockCore

final class SmartRunTests: XCTestCase {
    let device = SimulatorDevice(udid: "D", name: "Test", state: "Booted")

    @MainActor func testEscalationAndManualControl() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = temp.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let script = root.appendingPathComponent("flutter").resolvingSymlinksInPath()
        try """
        #!/usr/bin/python3
        import json, os, sys, time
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
            if message == "delayed":
                deadline=time.monotonic()+5
                while not os.path.exists("release") and time.monotonic() < deadline:
                    time.sleep(0.01)
            if message == "malformed":
                send({"id":command["id"],"result":{}})
                continue
            if message.startswith("Flutter failed to copy "):
                send({"id":command["id"],"error":message})
                continue
            code=int(open("code").read()) if message else 0
            send({"id":command["id"],"result":{"code":code,"message":message}})
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        var project = Project(name: "Test", path: root.path)
        project.sdkPath = script.path
        let spec = "name: example\ndependencies:\n  flutter:\n    sdk: flutter\n"
        try spec.write(to: root.appendingPathComponent("pubspec.yaml"), atomically: true, encoding: .utf8)
        let overrides = root.appendingPathComponent("pubspec_overrides.yaml")
        try "dependency_overrides: {}".write(to: overrides, atomically: true, encoding: .utf8)
        let pluginFile = root.appendingPathComponent(".flutter-plugins-dependencies")
        let plugins = #"{"plugins":{"ios":[{"name":"plugin","path":"plugin/"}]}}"#
        try plugins.write(to: pluginFile, atomically: true, encoding: .utf8)
        let manager = SessionManager(simulators: SimulatorService())
        let session = manager.session(for: project.id, deviceID: device.id)
        try session.start(
            executable: script.path, project: project, device: device, bundleID: "test", captureDartConsole: false)
        defer { session.stop() }
        func wait(until done: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while !done() {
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
        try await wait { session.state == .running }
        try setup("")
        manager.smartRun(project: project, device: device, globalSDK: nil)
        manager.smartRun(project: project, device: device, globalSDK: nil)
        try await wait { session.state == .running }
        XCTAssertEqual(commands(), ["reload"])
        let launch = session.launchID
        func assertHotReload() async throws {
            try setup("")
            manager.smartRun(project: project, device: device, globalSDK: nil)
            try await wait { session.state == .running }
            XCTAssertEqual(commands(), ["reload"])
            XCTAssertEqual(session.launchID, launch)
            XCTAssertNil(session.error)
        }
        try FileManager.default.moveItem(at: overrides, to: temp.appendingPathComponent("pubspec_overrides.yaml"))
        try await assertHotReload()
        try (spec + "  provider: any\n").write(
            to: root.appendingPathComponent("pubspec.yaml"), atomically: true, encoding: .utf8)
        try await assertHotReload()
        let runner = root.appendingPathComponent("ios/Runner")
        try FileManager.default.createDirectory(at: runner, withIntermediateDirectories: true)
        try "let value = 1".write(to: runner.appendingPathComponent("AppDelegate.swift"), atomically: true, encoding: .utf8)
        try await assertHotReload()
        try #"{"plugins":{"ios":[]}}"#.write(to: pluginFile, atomically: true, encoding: .utf8)
        try await assertHotReload()
        try "{".write(to: pluginFile, atomically: true, encoding: .utf8)
        try await assertHotReload()

        let rejection = "Reload rejected: Try performing a hot restart instead."
        try setup(rejection)
        session.restart(full: false)
        try await wait { session.state == .running }
        XCTAssertEqual(commands(), ["reload"])
        XCTAssertEqual(session.error, rejection)
        try setup(rejection)
        manager.smartRun(project: project, device: device, globalSDK: nil)
        try await wait { session.state == .running }
        XCTAssertEqual(commands(), ["reload", "restart"])
        XCTAssertNil(session.error)
        let missingAsset = """
            Flutter failed to copy /app/assets/audio.mp3 to /tmp/build/flutter_assets/assets/audio.mp3 due to source location error. The file or directory could not be found.
            PathNotFoundException: Cannot open file, path = '/app/assets/audio.mp3' (OS Error: No such file or directory, errno = 2)
            """
        try setup(missingAsset)
        session.restart(full: false)
        try await wait { session.state == .running }
        XCTAssertEqual(commands(), ["reload"])
        XCTAssertNotNil(session.error)
        try setup("", "Compilation failed")
        session.restart(full: true)
        try await wait { session.state == .running }
        XCTAssertEqual(commands(), ["restart"])
        XCTAssertEqual(session.error, "Compilation failed")

        for (code, message) in [
            (1005, "Unable to hot reload application due to an unrecoverable error in the source code."),
            (1, "hot reload failed to complete"),
            (1, "Reloaded 3 of 123 libraries"),
            (1, "Reloaded 0 libraries"),
            (1, "DevFS synchronization failed"),
            (1, "Compilation failed"),
            (1, "Unknown error"),
            (1, "hotRestart not supported"),
            (1, "No Dart isolates found"),
            (99, "No Dart isolates found"),
            (2, "Application isolate not found"),
            (1, missingAsset),
            (1, missingAsset.replacingOccurrences(of: "flutter_assets", with: "other")),
            (1, "malformed"),
        ] {
            try setup(message, code: code)
            session.smartRestart { XCTFail("Hot Restart should suffice: \(message)") }
            try await wait { session.state == .running }
            XCTAssertEqual(commands(), ["reload", "restart"], message)
            XCTAssertNil(session.error, message)
        }
        for message in [
            "DevFS synchronization failed", "hot restart failed to complete: Compilation failed",
            "hotRestart not supported", missingAsset, "malformed",
        ] {
            try setup(message, message)
            var reruns = 0
            session.smartRestart {
                XCTAssertEqual(commands(), ["reload", "restart"], message)
                reruns += 1
            }
            try await wait { session.state == .running }
            XCTAssertEqual(reruns, 1, message)
        }

        // A failed fallback launch check must leave the existing session alive.
        project.sdkPath = temp.appendingPathComponent("missing").path
        try setup("Compilation failed", "Compilation failed")
        manager.smartRun(project: project, device: device, globalSDK: nil)
        try await wait { session.state == .running }
        XCTAssertEqual(commands(), ["reload", "restart"])
        XCTAssertThrowsError(try FlutterSDKResolver.resolve(project: project, global: nil)) { error in
            XCTAssertEqual(session.error, error.localizedDescription)
        }
        XCTAssertTrue(session.isAlive)
        XCTAssertEqual(session.launchID, launch)
        XCTAssertTrue(manager.rerunningIDs.isEmpty)

        try setup("delayed", "Compilation failed")
        session.smartRestart { XCTFail("Stop must cancel Smart Run") }
        try await wait { commands() == ["reload"] }
        XCTAssertTrue(session.canStop)
        session.stop()
        try "".write(to: root.appendingPathComponent("release"), atomically: true, encoding: .utf8)
        await manager.waitForStop()
        XCTAssertEqual(commands(), ["reload"])
        XCTAssertFalse(session.isAlive)
    }
}
