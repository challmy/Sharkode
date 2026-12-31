import Foundation
import XCTest

final class AccountPoolAndGateTests: XCTestCase {
    func testCloudAccountClientConnectionPoolSupportsConcurrentPulls() {
        XCTAssertGreaterThanOrEqual(
            CloudAccount.client.configuration.httpMaximumConnectionsPerHost,
            24
        )
    }

    func testSignalGateRejectsNonFiniteReplayAndOutOfWindow() {
        let gate = SignalGate()
        let now = 1_700_000_000.0
        let first = UUID()

        XCTAssertTrue(gate.accept(first, expires: now + 15, now: now))
        XCTAssertFalse(gate.accept(first, expires: now + 15, now: now), "Replay of same ID must fail")

        XCTAssertFalse(gate.accept(UUID(), expires: now - 0.1, now: now))
        XCTAssertFalse(gate.accept(UUID(), expires: now + 60.1, now: now))
        XCTAssertFalse(gate.accept(UUID(), expires: .nan, now: now))
        XCTAssertFalse(gate.accept(UUID(), expires: .infinity, now: now))
        XCTAssertFalse(gate.accept(UUID(), expires: -.infinity, now: now))
        XCTAssertFalse(gate.accept(UUID(), expires: now + 10, now: .nan))
        XCTAssertFalse(gate.accept(UUID(), expires: now + 10, now: .infinity))
    }
}
