import Combine
import XCTest

@testable import SimFlutDockCore

final class LogPublishingTests: XCTestCase {
    @MainActor func testLogBurstNotifiesObserversOncePerBatchAndKeepsEveryLine() async throws {
        let session = FlutterSession(projectID: UUID())
        var notifications = 0
        var delivered = expectation(description: "First batch announced")
        delivered.assertForOverFulfill = false
        let subscription = session.objectWillChange.sink {
            notifications += 1
            delivered.fulfill()
        }
        defer { subscription.cancel() }

        // Lines arrive one per runloop turn, like messages from the VM service.
        for number in 0..<200 {
            session.append("line \(number)")
            await Task.yield()
        }
        XCTAssertEqual(session.logs.count, 200)
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertLessThanOrEqual(notifications, 2)

        // A line after a delivered batch must be announced too.
        try await Task.sleep(nanoseconds: 500_000_000)
        notifications = 0
        delivered = expectation(description: "Later line announced")
        session.append("later")
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(notifications, 1)
        XCTAssertEqual(session.logs.last?.text, "later")
    }

    @MainActor func testClearingLogsIsAnnouncedImmediately() {
        let session = FlutterSession(projectID: UUID())
        session.append("line")
        var notifications = 0
        let subscription = session.objectWillChange.sink { notifications += 1 }
        defer { subscription.cancel() }
        session.clearLogs()
        XCTAssertEqual(notifications, 1)
        XCTAssertTrue(session.logs.isEmpty)
    }
}
