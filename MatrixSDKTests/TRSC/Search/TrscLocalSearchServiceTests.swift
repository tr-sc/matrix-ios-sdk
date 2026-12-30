//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import MatrixSDK
import XCTest

@testable import MatrixSDK

@MainActor
final class TrscLocalSearchServiceTests: XCTestCase {
    private final class Enumerator: NSObject, MXEventsEnumerator {
        var batches: [[MXEvent]] = []
        var nextEvent: MXEvent! { nil }
        var remaining: UInt { UInt(batches.flatMap { $0 }.count) }

        func nextEventsBatch(_ eventsCount: UInt, threadId: String!) -> [MXEvent]! {
            guard !batches.isEmpty else { return nil }
            return batches.removeFirst()
        }
    }

    private final class Store: MXMemoryStore {
        let enumerator = Enumerator()
        override func messagesEnumerator(forRoom roomId: String) -> MXEventsEnumerator {
            enumerator
        }
    }

    private final class Session: MXSession {
        let testStore = Store()
        var testRooms: [MXRoom] = []
        override var myUserId: String! { "@me:test" }
        override var store: MXStore! { testStore }
        override func __rooms() -> [MXRoom]! { testRooms }
        override func decryptEvents(_ events: [MXEvent]!, inTimeline timeline: String!,
                                    onComplete: (([MXEvent]?) -> Void)!) {
            onComplete([])
        }
    }

    private final class Room: MXRoom {
        var testSummary: MXRoomSummary!
        override var summary: MXRoomSummary! { testSummary }
    }

    private var session: Session!
    private var service: TrscLocalSearchService!

    override func setUp() async throws {
        TrscIndexableText.transform = nil
        TrscIndexableText.captionTransform = nil
        session = Session()
        let room = Room(roomId: "!thermal:test", matrixSession: session, andStore: session.store)!
        room.testSummary = MXRoomSummary(roomId: "!thermal:test", andMatrixSession: nil)
        room.testSummary.membership = .join
        session.testRooms = [room]
        service = TrscLocalSearchService(session: session, initiallyActive: true)
    }

    override func tearDown() async throws {
        service.stopAndClear()
        TrscIndexableText.transform = nil
        TrscIndexableText.captionTransform = nil
    }

    private func message(_ id: String) -> MXEvent {
        MXEvent(fromJSON: [
            "event_id": id, "room_id": "!thermal:test", "sender": "@sender:test",
            "origin_server_ts": 1_000, "type": "m.room.message",
            "content": ["msgtype": "m.text", "body": id],
        ])!
    }

    private func redaction(_ id: String, target: String) -> MXEvent {
        MXEvent(fromJSON: [
            "event_id": id, "room_id": "!thermal:test", "sender": "@sender:test",
            "origin_server_ts": 2_000, "type": "m.room.redaction",
            "redacts": target, "content": [:],
        ])!
    }

    private func edit(_ id: String, target: String, body: String) -> MXEvent {
        MXEvent(fromJSON: [
            "event_id": id, "room_id": "!thermal:test", "sender": "@sender:test",
            "origin_server_ts": 2_000, "type": "m.room.message",
            "content": [
                "msgtype": "m.text",
                "body": body,
                "m.relates_to": ["rel_type": "m.replace", "event_id": target],
            ],
        ])!
    }

    private func encrypted(_ id: String) -> MXEvent {
        MXEvent(fromJSON: [
            "event_id": id, "room_id": "!thermal:test", "sender": "@sender:test",
            "origin_server_ts": 1_000, "type": "m.room.encrypted",
            "content": ["algorithm": "test"],
        ])!
    }

    private func hits() async -> [String] {
        await service.search(
            query: "event", kind: .text, joinedRoomIds: ["!thermal:test"], limit: 100, offset: 0
        ).hits.map(\.eventId).sorted()
    }

    func testPrioritizeIndexesStoredMessages() async {
        session.testStore.enumerator.batches = [[message("event-1"), message("event-2")]]
        await service.prioritize(roomId: "!thermal:test")
        let found = await hits()
        XCTAssertEqual(found, ["event-1", "event-2"])
    }

    func testLateDecryptionIndexesEncryptedMessage() async {
        let cipher = encrypted("$shared")
        session.store.storeEvent(forRoom: "!thermal:test", event: cipher, direction: .forwards)
        session.testStore.enumerator.batches = [[cipher]]
        await service.prioritize(roomId: "!thermal:test")
        let before = await hits()
        XCTAssertTrue(before.isEmpty)

        cipher.decryptionError = NSError(domain: "test", code: 1)
        let result = MXEventDecryptionResult()
        result.clearEvent = [
            "type": "m.room.message",
            "content": ["msgtype": "m.text", "body": "event secret"],
        ]
        session.applyDecryptionResult(result, to: cipher)
        for _ in 0..<100 { await Task.yield() }
        let after = await hits()
        XCTAssertEqual(after, ["$shared"])
    }

    func testRedactionInBackfillWinsOverStoredOriginal() async {
        session.testStore.enumerator.batches = [[redaction("$red", target: "event-1"), message("event-1")]]
        await service.prioritize(roomId: "!thermal:test")
        let found = await hits()
        XCTAssertTrue(found.isEmpty)
    }

    private func indexable(
        _ id: String,
        body: String,
        ts: Int64 = 1_000,
        expiresAtMs: Int64? = nil
    ) -> TrscIndexableEvent {
        TrscIndexableEvent(
            eventId: id, roomId: "!thermal:test", originServerTs: ts,
            senderId: "@sender:test", msgType: kMXMessageTypeText, body: body,
            mediaUrl: nil, fileName: nil, replacesEventId: nil, expiresAtMs: expiresAtMs
        )
    }

    func testIndexHistoryRejectsHiddenAndExpired() async {
        service.setHiddenBefore(["!thermal:test": 1_500])
        let hidden = await service.indexHistory(
            indexable("hidden", body: "hidden event", ts: 1_000), ownerUserId: "@me:test"
        )
        XCTAssertFalse(hidden)

        service.setHiddenBefore([:])
        let expired = await service.indexHistory(
            indexable("expired", body: "expired event", ts: 2_000, expiresAtMs: 1),
            ownerUserId: "@me:test"
        )
        XCTAssertFalse(expired)
    }

    func testExpiredStoredMessageIsNotIndexed() async {
        let expired = MXEvent(fromJSON: [
            "event_id": "expired-stored", "room_id": "!thermal:test", "sender": "@sender:test",
            "origin_server_ts": 1_000, "type": "m.room.message",
            "content": ["msgtype": "m.text", "body": "expired stored"],
            "unsigned": ["im.trsc.expires_at": 2_000],
        ])!
        session.testStore.enumerator.batches = [[expired]]
        await service.prioritize(roomId: "!thermal:test")
        let page = await service.search(
            query: "expired", kind: .text, joinedRoomIds: ["!thermal:test"], limit: 20, offset: 0
        )
        XCTAssertTrue(page.hits.isEmpty)
    }

    func testIndexStatusStreamYieldsCurrentStatus() async {
        var iterator = service.indexStatus().makeAsyncIterator()
        let status = await iterator.next()
        XCTAssertEqual(status?.isRunning, false)
    }

    func testIndexRoomAliasIndexes() async {
        session.testStore.enumerator.batches = [[message("event-alias")]]
        await service.indexRoom("!thermal:test")
        let found = await hits()
        XCTAssertEqual(found, ["event-alias"])
    }

    func testRedactionNotificationRemovesMessage() async {
        session.testStore.enumerator.batches = [[message("event-1")]]
        await service.prioritize(roomId: "!thermal:test")
        let before = await hits()
        XCTAssertEqual(before, ["event-1"])

        await service.remove(eventId: "event-1", roomId: "!thermal:test")
        let after = await hits()
        XCTAssertTrue(after.isEmpty)
    }

    func testEditBeforeOriginalIsAppliedInStoreBackfill() async {
        session.testStore.enumerator.batches = [[
            edit("event-edit", target: "event-1", body: "event edited"),
            message("event-1"),
        ]]
        await service.prioritize(roomId: "!thermal:test")
        let page = await service.search(
            query: "edited", kind: .text, joinedRoomIds: ["!thermal:test"], limit: 20, offset: 0
        )
        XCTAssertEqual(page.hits.map(\.eventId), ["event-1"])
    }

    func testIngestBudgetIndexesBothRemainingEvents() async {
        let firstBatch = (0..<1998).map { message("event-\($0)") }
        let secondBatch = [message("event-1998"), message("event-1999")]
        session.testStore.enumerator.batches = [firstBatch, secondBatch]
        await service.prioritize(roomId: "!thermal:test")
        let rows = await service.rows(forEventIds: ["event-1998", "event-1999"])
        XCTAssertEqual(Set(rows.map(\.eventId)), ["event-1998", "event-1999"])
    }
}
