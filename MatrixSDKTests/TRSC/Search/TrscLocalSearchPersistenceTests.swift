//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import XCTest

@testable import MatrixSDK

final class TrscLocalSearchPersistenceTests: XCTestCase {
    private var sandbox: MXSQLiteTestSandbox!
    private var database: MXSQLiteDatabase!

    override func setUp() async throws {
        sandbox = MXSQLiteTestSandbox(name)
        database = try sandbox.openWithSchema()
        try database.write { connection in
            try connection.run("INSERT INTO room (rid, room_id) VALUES (1, '!r1')", bind: nil)
        }
    }

    override func tearDown() {
        database.close()
        sandbox.remove()
    }

    private func event(_ id: String, body: String, ts: Int64 = 1) -> TrscIndexableEvent {
        TrscIndexableEvent(
            eventId: id, roomId: "!r1", originServerTs: ts, senderId: "@a:x",
            msgType: kMXMessageTypeText, body: body, mediaUrl: nil, fileName: nil, replacesEventId: nil
        )
    }

    func testRowsSurviveReopen() async throws {
        let persistence = TrscLocalSearchPersistence(database: database)
        let engine = TrscLocalSearchEngine(persistence: persistence)
        let initial = persistence.load(formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@me:x")
        await engine.restore(
            ownerUserId: "@me:x", rows: initial.rows, tombstones: initial.tombstones,
            historyDepth: initial.historyDepth, historyTouched: initial.historyTouched
        )
        await engine.index(event("e1", body: "сохранённый текст"))
        await engine.index(event("e2", body: "второе сообщение", ts: 2))
        persistence.flush()

        database.close()
        database = try sandbox.openWithSchema()
        let reopened = TrscLocalSearchPersistence(database: database)
        let snapshot = reopened.load(formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@me:x")
        XCTAssertEqual(snapshot.rows["e1"]?.body, "сохранённый текст")
        XCTAssertEqual(snapshot.rows["e2"]?.body, "второе сообщение")

        let restored = TrscLocalSearchEngine(persistence: reopened)
        await restored.restore(
            ownerUserId: "@me:x", rows: snapshot.rows, tombstones: snapshot.tombstones,
            historyDepth: snapshot.historyDepth, historyTouched: snapshot.historyTouched
        )
        let page = await restored.search(query: "сохран", kind: .text, joinedRoomIds: ["!r1"], limit: 20, offset: 0)
        XCTAssertEqual(page.hits.map(\.eventId), ["e1"])
    }

    func testFormatChangeResetsOnlyIndex() async throws {
        let persistence = TrscLocalSearchPersistence(database: database)
        let engine = TrscLocalSearchEngine(persistence: persistence)
        _ = persistence.load(formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@me:x")
        await engine.index(event("e1", body: "старый формат"))
        persistence.flush()

        let snapshot = persistence.load(formatVersion: TrscLocalSearchTypes.formatVersion + 1, ownerUserId: "@me:x")
        XCTAssertTrue(snapshot.rows.isEmpty)
        XCTAssertEqual(database.readValue { $0.scalarInt("SELECT count(*) FROM room") }, 1, "события стора не трогаются")
    }

    func testAccountChangeResetsIndex() async throws {
        let persistence = TrscLocalSearchPersistence(database: database)
        let engine = TrscLocalSearchEngine(persistence: persistence)
        let initial = persistence.load(formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@old:x")
        await engine.restore(
            ownerUserId: "@old:x", rows: initial.rows, tombstones: initial.tombstones,
            historyDepth: initial.historyDepth, historyTouched: initial.historyTouched
        )
        await engine.index(event("e1", body: "чужое"))
        persistence.flush()

        let snapshot = persistence.load(formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@new:x")
        XCTAssertTrue(snapshot.rows.isEmpty)
    }

    func testTombstoneAndHistoryDepthSurviveReopen() async throws {
        let persistence = TrscLocalSearchPersistence(database: database)
        let engine = TrscLocalSearchEngine(persistence: persistence)
        let initial = persistence.load(formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@me:x")
        await engine.restore(
            ownerUserId: "@me:x", rows: initial.rows, tombstones: initial.tombstones,
            historyDepth: initial.historyDepth, historyTouched: initial.historyTouched
        )
        await engine.index(event("e1", body: "удаляемое"))
        await engine.remove(eventId: "e1", roomId: "!r1", ownerUserId: "@me:x")
        await engine.saveHistoryDepth(roomId: "!r1", token: "t1", reachedStart: false)
        persistence.flush()

        database.close()
        database = try sandbox.openWithSchema()
        let snapshot = TrscLocalSearchPersistence(database: database)
            .load(formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@me:x")
        XCTAssertTrue(snapshot.rows.isEmpty)
        XCTAssertTrue(snapshot.tombstones.contains("e1"))
        XCTAssertEqual(snapshot.historyDepth["!r1"]?.token, "t1")
    }

    private var futureNow: Int64 { 1_900_000_000_000 }

    func testSQLSearchUsesPersistedFTSIndex() async throws {
        let persistence = TrscLocalSearchPersistence(database: database)
        let engine = TrscLocalSearchEngine(persistence: persistence)
        let initial = persistence.load(formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@me:x")
        await engine.restore(
            ownerUserId: "@me:x", rows: initial.rows, tombstones: initial.tombstones,
            historyDepth: initial.historyDepth, historyTouched: initial.historyTouched
        )
        await engine.index(event("e1", body: "привет мир"))
        await engine.index(event("e2", body: "другой текст", ts: 2))
        persistence.flush()
        XCTAssertTrue(persistence.hasFTS)

        let page = persistence.search(
            query: "прив", kind: .text, joinedRoomIds: ["!r1"], limit: 20, offset: 0,
            roomId: nil, senderId: nil, hiddenBefore: [:], now: futureNow
        )
        XCTAssertEqual(page?.hits.map(\.eventId), ["e1"])
        XCTAssertEqual(
            persistence.count(
                query: "прив", kind: .text, roomId: nil, senderId: nil,
                hiddenBefore: [:], now: futureNow
            ),
            1
        )
    }

    func testSQLRoomMatchesHonoursHashtags() async throws {
        let persistence = TrscLocalSearchPersistence(database: database)
        let engine = TrscLocalSearchEngine(persistence: persistence)
        let initial = persistence.load(formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@me:x")
        await engine.restore(
            ownerUserId: "@me:x", rows: initial.rows, tombstones: initial.tombstones,
            historyDepth: initial.historyDepth, historyTouched: initial.historyTouched
        )
        await engine.index(event("e1", body: "привет #тег"))
        await engine.index(event("e2", body: "тег без решетки", ts: 2))
        persistence.flush()

        let matches = persistence.roomMatches(
            roomId: "!r1", query: "#тег", sender: nil, limit: 20,
            hiddenBefore: [:], now: futureNow
        )
        XCTAssertEqual(matches?.eventIds, ["e1"])
        XCTAssertEqual(matches?.total, 1)
    }

    func testSQLSearchHonoursHiddenMark() async throws {
        let persistence = TrscLocalSearchPersistence(database: database)
        let engine = TrscLocalSearchEngine(persistence: persistence)
        let initial = persistence.load(formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@me:x")
        await engine.restore(
            ownerUserId: "@me:x", rows: initial.rows, tombstones: initial.tombstones,
            historyDepth: initial.historyDepth, historyTouched: initial.historyTouched
        )
        await engine.index(event("e1", body: "скрытый текст", ts: 100))
        await engine.index(event("e2", body: "видимый текст", ts: 200))
        persistence.flush()

        let page = persistence.search(
            query: "текст", kind: .text, joinedRoomIds: ["!r1"], limit: 20, offset: 0,
            roomId: nil, senderId: nil, hiddenBefore: ["!r1": 150], now: futureNow
        )
        XCTAssertEqual(page?.hits.map(\.eventId), ["e2"])
        let other = persistence.search(
            query: "текст", kind: .text, joinedRoomIds: ["!left"], limit: 20, offset: 0,
            roomId: nil, senderId: nil, hiddenBefore: [:], now: futureNow
        )
        XCTAssertTrue(other?.hits.isEmpty ?? false)
    }
}
