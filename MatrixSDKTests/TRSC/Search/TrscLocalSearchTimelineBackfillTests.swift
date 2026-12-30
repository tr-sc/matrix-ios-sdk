//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import MatrixSDK
import XCTest

@testable import MatrixSDK

@MainActor
final class TrscLocalSearchTimelineBackfillTests: XCTestCase {
    private final class Session: MXSession {
        let testStore: MXSQLiteStore
        var testRooms: [MXRoom] = []
        let userId: String

        init(store: MXSQLiteStore, userId: String) {
            self.testStore = store
            self.userId = userId
            super.init()
        }

        override var myUserId: String! { userId }
        override var store: MXStore! { testStore }
        override func __rooms() -> [MXRoom]! { testRooms }
    }

    private final class Room: MXRoom {
        var testSummary: MXRoomSummary!
        override var summary: MXRoomSummary! { testSummary }
    }

    private var sandbox: MXSQLiteTestSandbox!
    private var store: MXSQLiteStore!
    private var session: Session!
    private let userId = "@me:example.org"
    private let roomId = "!room:example.org"

    override func setUp() async throws {
        sandbox = MXSQLiteTestSandbox(name)
        store = try await openStore()
        let room = Room(roomId: roomId, matrixSession: nil, andStore: store)!
        room.testSummary = MXRoomSummary(roomId: roomId, andMatrixSession: nil)
        room.testSummary.membership = .join
        session = Session(store: store, userId: userId)
        session.testRooms = [room]
    }

    override func tearDown() {
        store?.close()
        sandbox?.remove()
    }

    private func openStore() async throws -> MXSQLiteStore {
        let store = MXSQLiteStore(keyProvider: sandbox.keys, rootDirectory: sandbox.directory, readOnly: false)
        let credentials = MXCredentials(homeServer: "https://example.org", userId: userId, accessToken: "t")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var resumed = false
            store.open(with: credentials, onComplete: {
                guard !resumed else { return }
                resumed = true
                continuation.resume()
            }, failure: { error in
                guard !resumed else { return }
                resumed = true
                continuation.resume(throwing: error ?? NSError(domain: "test", code: 1))
            })
        }
        return store
    }

    private func event(order: Int64, body: String) -> MXEvent {
        let event = MXEvent(fromJSON: [
            "event_id": "$e\(order)",
            "type": "m.room.message",
            "sender": "@other:example.org",
            "origin_server_ts": UInt64(1_700_000_000_000 + order),
            "content": ["msgtype": "m.text", "body": body],
            "unsigned": ["trsc.count": String(order)],
        ])!
        event.roomId = roomId
        return event
    }

    private func save(_ events: [MXEvent]) {
        store.noteSyncTimeline(inRoom: roomId, firstEvent: events.first, limited: false, prevBatch: nil)
        for event in events { store.storeEvent(forRoom: roomId, event: event, direction: .forwards) }
        store.flush()
    }

    func testTimelineBackfillRestoresAndCatchesUpNewEvents() async throws {
        save([
            event(order: 10, body: "like ten"),
            event(order: 20, body: "like twenty"),
            event(order: 30, body: "like thirty"),
        ])

        let first = TrscLocalSearchService(session: session, initiallyActive: true)
        await first.indexRoom(roomId)
        let firstPage = await first.search(
            query: "like", kind: .text, joinedRoomIds: [roomId], limit: 20, offset: 0
        )
        XCTAssertEqual(Set(firstPage.hits.map(\.eventId)), ["$e10", "$e20", "$e30"])

        save([event(order: 40, body: "new like forty")])

        let second = TrscLocalSearchService(session: session, initiallyActive: true)
        await second.indexRoom(roomId)
        let secondPage = await second.search(
            query: "new", kind: .text, joinedRoomIds: [roomId], limit: 20, offset: 0
        )
        XCTAssertEqual(secondPage.hits.map(\.eventId), ["$e40"])
        let all = await second.search(
            query: "like", kind: .text, joinedRoomIds: [roomId], limit: 20, offset: 0
        )
        XCTAssertEqual(Set(all.hits.map(\.eventId)), ["$e10", "$e20", "$e30", "$e40"])
    }

    func testLiveUndecryptableMessageIsQueuedForRetry() async throws {
        let service = TrscLocalSearchService(session: session, initiallyActive: true)
        await service.prioritize(roomId: roomId)
        let encrypted = MXEvent(fromJSON: [
            "event_id": "$encrypted",
            "room_id": roomId,
            "sender": "@other:example.org",
            "origin_server_ts": 1_700_000_000_000,
            "type": "m.room.encrypted",
            "content": ["algorithm": "test"],
        ])!
        service.indexLive(event: encrypted)
        _ = await service.search(
            query: "anything", kind: .text, joinedRoomIds: [roomId], limit: 1, offset: 0
        )
        let pending: [String]? = store.database?.readValue { connection in
            try? connection.query(
                "SELECT event_id FROM trsc_search_pending",
                bind: nil,
                row: { $0.text(at: 0) }
            ) as? [String]
        }
        XCTAssertEqual(pending, ["$encrypted"])
    }

    func testRedactionInOtherRoomKeepsPendingForTargetRoom() async throws {
        let service = TrscLocalSearchService(session: session, initiallyActive: true)
        await service.prioritize(roomId: roomId)
        let sharedId = "$shared-utd"
        let encrypted = MXEvent(fromJSON: [
            "event_id": sharedId,
            "room_id": "!a:example.org",
            "sender": "@other:example.org",
            "origin_server_ts": 1_700_000_000_000,
            "type": "m.room.encrypted",
            "content": ["algorithm": "test"],
        ])!
        service.indexLive(event: encrypted)
        let redaction = MXEvent(fromJSON: [
            "event_id": "$red-other",
            "room_id": "!b:example.org",
            "sender": "@other:example.org",
            "origin_server_ts": 1_700_000_001_000,
            "type": "m.room.redaction",
            "redacts": sharedId,
            "content": [:],
        ])!
        service.indexLive(event: redaction)
        _ = await service.search(
            query: "anything", kind: .text, joinedRoomIds: [roomId], limit: 1, offset: 0
        )
        let pending: [String]? = store.database?.readValue { connection in
            try? connection.query(
                "SELECT event_id || '|' || room_id FROM trsc_search_pending",
                bind: nil,
                row: { $0.text(at: 0) }
            ) as? [String]
        }
        XCTAssertEqual(pending, ["\(sharedId)|!a:example.org"])
    }
}
