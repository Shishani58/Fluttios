import Foundation

/// A separate VM-service connection makes Dart stdout/stderr specific to one app,
/// even when simctl logs from several executables all named Runner.
@MainActor public final class DartConsole {
    private var socket: URLSessionWebSocketTask?
    private var receiver: Task<Void, Never>?
    private var rpc: MachineClient!
    private var closed = false
    private var resumingIsolates: Set<String> = []
    public var onOutput: ((Data, Bool) -> Void)?
    public var onDisconnect: ((Error) -> Void)?
    public init() {
        rpc = MachineClient(arrayWrapped: false) { [weak self] data in
            guard let self, let socket = self.socket, !self.closed else { throw SimFlutDockError.exited }
            Task { [weak self] in
                do { try await socket.send(.string(String(decoding: data, as: UTF8.self))) } catch {
                    self?.failed(error)
                }
            }
        }
    }
    init(rpc: MachineClient) {
        self.rpc = rpc
    }
    public func connectAndResume(_ url: URL) async throws {
        // VM-service URLs come from the owned flutter process. Only local transports are needed.
        guard ["ws", "wss"].contains(url.scheme ?? ""), ["127.0.0.1", "localhost", "::1"].contains(url.host ?? "")
        else {
            throw SimFlutDockError.message(L10n.text("Flutter returned an unsupported Dart VM address."))
        }
        let socket = URLSession.shared.webSocketTask(with: url)
        // A large write arrives as a single message. Exceeding the 1 MiB default
        // drops the whole connection.
        socket.maximumMessageSize = 64 * 1_024 * 1_024
        self.socket = socket
        socket.resume()
        receiver = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await socket.receive()
                    let data: Data
                    switch message {
                    case .data(let bytes): data = bytes
                    case .string(let string): data = Data(string.utf8)
                    @unknown default: continue
                    }
                    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    self?.receive(object)
                } catch {
                    if !Task.isCancelled { self?.failed(error) }
                    return
                }
            }
        }
        _ = try await rpc.request("streamListen", params: ["streamId": "Stdout"], timeout: 20)
        _ = try await rpc.request("streamListen", params: ["streamId": "Stderr"], timeout: 20)
        // --start-paused also pauses isolates spawned after main resumes (e.g. Drift).
        // Listen before the snapshot so none can appear between discovery and subscription.
        _ = try await rpc.request("streamListen", params: ["streamId": "Debug"], timeout: 20)
        try await resumePausedIsolates()
    }
    public func resumePausedIsolates() async throws {
        try await recoverStartupTimeout {
            let vm = try await rpc.request("getVM", params: [:], timeout: 20)
            let result = vm["result"] as? [String: Any]
            guard let isolates = result?["isolates"] as? [[String: Any]], !isolates.isEmpty else {
                throw SimFlutDockError.message(L10n.text("Dart VM did not return the main isolate."))
            }
            for isolate in isolates {
                guard let id = isolate["id"] as? String, isolate["isSystemIsolate"] as? Bool != true else { continue }
                if try await !resumeStartupIsolate(id) { keepResuming(id) }
            }
        }
    }
    // A paused isolate sends no second PauseStart, so giving up would leave it frozen.
    private func keepResuming(_ id: String) {
        Task { [weak self] in
            do { while try await self?.resumeStartupIsolate(id) == false {} } catch { self?.failed(error) }
        }
    }
    /// Returns false when the VM did not answer in time and the isolate may still be paused.
    private func resumeStartupIsolate(_ id: String) async throws -> Bool {
        guard !closed, resumingIsolates.insert(id).inserted else { return true }
        defer { resumingIsolates.remove(id) }
        return try await recoverStartupTimeout(isolateID: id) {
            let detail = try await rpc.request("getIsolate", params: ["isolateId": id], timeout: 20)
            let state = (detail["result"] as? [String: Any])?["pauseEvent"] as? [String: Any]
            // A timed-out resume may have succeeded. Recheck before retrying so a
            // later breakpoint is never resumed by a stale startup event.
            if !closed, state?["kind"] as? String == "PauseStart" {
                _ = try await rpc.request("resume", params: ["isolateId": id], timeout: 20)
            }
        }
    }
    @discardableResult private func recoverStartupTimeout(
        isolateID: String = "VM", _ operation: () async throws -> Void
    ) async throws -> Bool {
        for attempt in 0..<2 {
            guard !closed else { return true }
            do {
                try await operation()
                return true
            } catch let error as SimFlutDockError {
                guard case .timeout = error else { throw error }
                if attempt == 1 {
                    // An RPC timeout does not establish that the WebSocket disconnected.
                    onOutput?(Data("[Dart VM][\(isolateID)] \(error.localizedDescription)\n".utf8), true)
                }
            }
        }
        return false
    }
    /// Heap usage of the main Dart isolate; not the application's total RSS.
    public func mainIsolateHeapBytes() async throws -> Int64? {
        guard !closed, socket != nil else { return nil }
        try Task.checkCancellation()
        let vm = try await rpc.request("getVM", params: [:], timeout: 4)
        guard let isolates = (vm["result"] as? [String: Any])?["isolates"] as? [[String: Any]],
            let main = isolates.first(where: {
                $0["name"] as? String == "main" && $0["isSystemIsolate"] as? Bool != true
            }),
            let id = main["id"] as? String
        else { return nil }
        try Task.checkCancellation()
        let usage = try await rpc.request("getMemoryUsage", params: ["isolateId": id], timeout: 4)
        return Self.heapBytes(from: usage)
    }

    nonisolated static func heapBytes(from response: [String: Any]) -> Int64? {
        guard let result = response["result"] as? [String: Any],
            result["type"] as? String == "MemoryUsage",
            let bytes = result["heapUsage"] as? NSNumber,
            CFGetTypeID(bytes) != CFBooleanGetTypeID(),
            bytes.doubleValue >= 0, bytes.doubleValue < Double(Int64.max),
            bytes.doubleValue.rounded(.towardZero) == bytes.doubleValue
        else { return nil }
        return bytes.int64Value
    }
    public func receive(_ object: [String: Any]) {
        if rpc.receive(object) { return }
        if !closed, object["method"] as? String == "streamNotify",
            let params = object["params"] as? [String: Any], params["streamId"] as? String == "Debug",
            let event = params["event"] as? [String: Any], event["kind"] as? String == "PauseStart",
            let isolate = event["isolate"] as? [String: Any], isolate["isSystemIsolate"] as? Bool != true,
            let id = isolate["id"] as? String
        {
            keepResuming(id)
            return
        }
        guard object["method"] as? String == "streamNotify", let params = object["params"] as? [String: Any],
            let stream = params["streamId"] as? String, ["Stdout", "Stderr"].contains(stream),
            let event = params["event"] as? [String: Any], event["kind"] as? String == "WriteEvent",
            let bytes = event["bytes"] as? String, let data = Data(base64Encoded: bytes)
        else { return }
        onOutput?(data, stream == "Stderr")
    }
    private func failed(_ error: Error) {
        guard !closed else { return }
        rpc.close(error: error)
        onDisconnect?(error)
        close()
    }
    public func close() {
        closed = true
        rpc.close()
        receiver?.cancel()
        receiver = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
    }
}
