import Network
import XCTest

@testable import SimFlutDockCore

final class DartConsoleTransportTests: XCTestCase {
    @MainActor func testOutputLargerThanOneMebibyteKeepsConsoleConnected() async throws {
        let server = try VMServiceStub(outputBytes: 2_000_000)
        defer { server.cancel() }
        let url = try await server.start()
        let console = DartConsole()
        defer { console.close() }
        let delivered = expectation(description: "Large output delivered or connection lost")
        var received = 0
        var disconnect: Error?
        console.onOutput = { data, _ in
            received += data.count
            delivered.fulfill()
        }
        console.onDisconnect = {
            disconnect = $0
            delivered.fulfill()
        }
        try await console.connectAndResume(url)
        server.sendOutput()
        await fulfillment(of: [delivered], timeout: 10)
        XCTAssertNil(disconnect)
        XCTAssertEqual(received, 2_000_000)
    }
}

/// Answers the startup RPCs over a real loopback WebSocket.
private final class VMServiceStub: @unchecked Sendable {
    private let queue = DispatchQueue(label: "vm-service-stub")
    private let listener: NWListener
    private let outputBytes: Int
    private var connection: NWConnection?

    init(outputBytes: Int) throws {
        self.outputBytes = outputBytes
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connection = connection
            connection.start(queue: self.queue)
            self.receive(connection)
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: URL(string: "ws://127.0.0.1:\(listener.port!.rawValue)/ws")!)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func sendOutput() {
        queue.async { [self] in
            let bytes = Data(repeating: 120, count: outputBytes).base64EncodedString()
            send([
                "method": "streamNotify",
                "params": ["streamId": "Stdout", "event": ["kind": "WriteEvent", "bytes": bytes]],
            ])
        }
    }

    func cancel() {
        queue.sync { connection?.cancel() }
        listener.cancel()
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil, let data,
                let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let id = request["id"]
            else { return }
            let result: [String: Any]
            switch request["method"] as? String {
            case "getVM": result = ["isolates": [["id": "main"]]]
            case "getIsolate": result = ["pauseEvent": ["kind": "Resume"]]
            default: result = ["type": "Success"]
            }
            self.send(["id": id, "result": result])
            self.receive(connection)
        }
    }

    private func send(_ object: [String: Any]) {
        let context = NWConnection.ContentContext(
            identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection?.send(
            content: try? JSONSerialization.data(withJSONObject: object), contentContext: context,
            isComplete: true, completion: .idempotent)
    }
}
