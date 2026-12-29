//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

#if os(iOS) || os(tvOS)
import UIKit
import XCTest

@testable import MatrixSDK

@MainActor
final class TrscLocalSearchActivityGateTests: XCTestCase {
    func testWaitsForActiveNotification() async {
        let center = NotificationCenter()
        let gate = TrscLocalSearchActivityGate(notificationCenter: center, initiallyActive: false)
        let waiter = Task { await gate.waitUntilActive() }
        await Task.yield()
        XCTAssertEqual(gate.waitingCount, 1)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let active = await waiter.value
        XCTAssertTrue(active)
        XCTAssertEqual(gate.waitingCount, 0)
    }

    func testCancellationReleasesWaiter() async {
        let gate = TrscLocalSearchActivityGate(initiallyActive: false)
        let waiter = Task { await gate.waitUntilActive() }
        await Task.yield()
        waiter.cancel()
        let active = await waiter.value
        XCTAssertFalse(active)
    }
}
#endif
