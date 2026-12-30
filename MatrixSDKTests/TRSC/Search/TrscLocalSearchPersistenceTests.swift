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

    private func restoredEngine(
        _ persistence: TrscLocalSearchPersistence,
        owner: String = "@me:x"
    ) async -> TrscLocalSearchEngine {
        let engine = TrscLocalSearchEngine(persistence: persistence)
        let initial = persistence.load(formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: owner)
        await engine.restore(
            ownerUserId: owner, rows: initial.rows, tombstones: initial.tombstones,
            historyDepth: initial.historyDepth, historyTouched: initial.historyTouched
        )
        return engine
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
        XCTAssertTrue(snapshot.tombstones.contains(TrscRoomEventKey(roomId: "!r1", eventId: "e1")))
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

    func testFTSDoesNotKeepReplacedOrDeletedTerms() async throws {
        let persistence = TrscLocalSearchPersistence(database: database)
        let engine = await restoredEngine(persistence)
        await engine.index(event("a", body: "alpha", ts: 1))
        await engine.index(TrscIndexableEvent(
            eventId: "a-edit", roomId: "!r1", originServerTs: 2, senderId: "@a:x",
            msgType: kMXMessageTypeText, body: "beta", mediaUrl: nil, fileName: nil,
            replacesEventId: "a"
        ))
        await engine.remove(eventId: "a", roomId: "!r1", ownerUserId: "@me:x")
        await engine.index(event("b", body: "gamma", ts: 3))
        persistence.flush()

        let alpha = persistence.search(
            query: "alpha", kind: .text, joinedRoomIds: ["!r1"], limit: 20, offset: 0,
            roomId: nil, senderId: nil, hiddenBefore: [:], now: futureNow
        )
        XCTAssertTrue(alpha?.hits.isEmpty ?? false)
        let beta = persistence.search(
            query: "beta", kind: .text, joinedRoomIds: ["!r1"], limit: 20, offset: 0,
            roomId: nil, senderId: nil, hiddenBefore: [:], now: futureNow
        )
        XCTAssertTrue(beta?.hits.isEmpty ?? false)
        let gamma = persistence.search(
            query: "gamma", kind: .text, joinedRoomIds: ["!r1"], limit: 20, offset: 0,
            roomId: nil, senderId: nil, hiddenBefore: [:], now: futureNow
        )
        XCTAssertEqual(gamma?.hits.map(\.eventId), ["b"])
    }

    func testOriginalAttachmentMetadataSurvivesReopen() async throws {
        let firstPersistence = TrscLocalSearchPersistence(database: database)
        let firstEngine = await restoredEngine(firstPersistence)
        await firstEngine.index(TrscIndexableEvent(
            eventId: "e1", roomId: "!r1", originServerTs: 1, senderId: "@a:x",
            msgType: kMXMessageTypeFile, body: "doc.pdf", mediaUrl: nil,
            fileName: "doc.pdf", replacesEventId: nil
        ))
        await firstEngine.index(TrscIndexableEvent(
            eventId: "e2", roomId: "!r1", originServerTs: 2, senderId: "@a:x",
            msgType: kMXMessageTypeFile, body: "doc.pdf", mediaUrl: nil, fileName: "doc.pdf",
            replacesEventId: "e1", byteSize: 123, attachmentUrl: "mxc://srv/new",
            mimeType: "application/pdf"
        ))
        firstPersistence.flush()

        database.close()
        database = try sandbox.openWithSchema()
        let persistence = TrscLocalSearchPersistence(database: database)
        let snapshot = persistence.load(
            formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@me:x"
        )
        let engine = TrscLocalSearchEngine(persistence: persistence)
        await engine.restore(
            ownerUserId: "@me:x", rows: snapshot.rows, tombstones: snapshot.tombstones,
            historyDepth: snapshot.historyDepth, historyTouched: snapshot.historyTouched
        )
        let edited = await engine.rows(forEventIds: ["e1"]).first
        XCTAssertEqual(edited?.attachmentUrl, "mxc://srv/new")
        await engine.remove(eventId: "e2", roomId: "!r1", ownerUserId: "@me:x")
        let restored = await engine.rows(forEventIds: ["e1"]).first
        XCTAssertNil(restored?.attachmentUrl)
        XCTAssertNil(restored?.mimeType)
        XCTAssertNil(restored?.byteSize)
    }

    func testFailedWriteReplaysBatchAndFallsBackToEngine() async throws {
        let material = try sandbox.material()
        var active: MXSQLiteDatabase? = database
        let persistence = TrscLocalSearchPersistence(databaseProvider: { active })
        let engine = await restoredEngine(persistence)
        await engine.index(event("e1", body: "alpha"))
        persistence.flush()

        database.close()
        let readOnly = try sandbox.open(material: material, readOnly: true)
        active = readOnly

        await engine.remove(eventId: "e1", roomId: "!r1", ownerUserId: "@me:x")
        await engine.index(event("e2", body: "beta", ts: 2))
        await engine.remove(eventId: "e2", roomId: "!r1", ownerUserId: "@me:x")
        persistence.flush()

        XCTAssertNil(persistence.search(
            query: "alpha", kind: .text, joinedRoomIds: ["!r1"], limit: 20, offset: 0,
            roomId: nil, senderId: nil, hiddenBefore: [:], now: futureNow
        ))

        readOnly.close()
        database = try sandbox.openWithSchema(material: material)
        active = database
        persistence.flush()

        let alpha = persistence.search(
            query: "alpha", kind: .text, joinedRoomIds: ["!r1"], limit: 20, offset: 0,
            roomId: nil, senderId: nil, hiddenBefore: [:], now: futureNow
        )
        let beta = persistence.search(
            query: "beta", kind: .text, joinedRoomIds: ["!r1"], limit: 20, offset: 0,
            roomId: nil, senderId: nil, hiddenBefore: [:], now: futureNow
        )
        XCTAssertTrue(alpha?.hits.isEmpty ?? false)
        XCTAssertTrue(beta?.hits.isEmpty ?? false)
        let tombstones = (database.read { connection -> Any? in
            try? connection.query(
                "SELECT event_id FROM trsc_search_deleted WHERE event_id = 'e2'",
                bind: nil,
                row: { $0.text(at: 0) }
            )
        }) as? [String] ?? []
        XCTAssertEqual(tombstones, ["e2"])
    }

    func testRowLimitEvictionDeletesFromSQLite() async throws {
        let persistence = TrscLocalSearchPersistence(database: database)
        let engine = await restoredEngine(persistence)
        await engine.setRowLimits(room: 2, total: 10)
        await engine.index(event("e1", body: "текст один", ts: 1))
        await engine.index(event("e2", body: "текст два", ts: 2))
        await engine.index(event("e3", body: "текст три", ts: 3))
        persistence.flush()

        let page = persistence.search(
            query: "текст", kind: .text, joinedRoomIds: ["!r1"], limit: 20, offset: 0,
            roomId: nil, senderId: nil, hiddenBefore: [:], now: futureNow
        )
        XCTAssertEqual(Set(page?.hits.map(\.eventId) ?? []), ["e2", "e3"])
        let count = database.readValue { $0.scalarInt("SELECT count(*) FROM trsc_search") }
        XCTAssertEqual(count, 2)
    }

    func testSQLLinksUseSharedParser() async throws {
        let persistence = TrscLocalSearchPersistence(database: database)
        let engine = await restoredEngine(persistence)
        await engine.index(event("e1", body: "см. https:// пример", ts: 1))
        await engine.index(event("e2", body: "https://example.com/a", ts: 2))
        persistence.flush()

        let page = persistence.search(
            query: "https", kind: .links, joinedRoomIds: ["!r1"], limit: 20, offset: 0,
            roomId: nil, senderId: nil, hiddenBefore: [:], now: futureNow
        )
        XCTAssertEqual(page?.hits.map(\.eventId), ["e2"])
        let count = persistence.count(
            query: "https", kind: .links, roomId: nil, senderId: nil,
            hiddenBefore: [:], now: futureNow
        )
        XCTAssertEqual(count, 1)
    }

    func testPendingIsScopedByRoom() async throws {
        let persistence = TrscLocalSearchPersistence(database: database)
        _ = persistence.load(formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@me:x")
        persistence.addPending(eventId: "e1", roomId: "!r1", ts: 1)
        persistence.addPending(eventId: "e1", roomId: "!r2", ts: 2)
        persistence.flush()

        let initial = persistence.load(
            formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@me:x"
        )
        XCTAssertEqual(initial.pending["!r1"], ["e1"])
        XCTAssertEqual(initial.pending["!r2"], ["e1"])

        persistence.removePending(eventId: "e1", roomId: "!r1")
        persistence.flush()
        let after = persistence.load(
            formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@me:x"
        )
        XCTAssertNil(after.pending["!r1"])
        XCTAssertEqual(after.pending["!r2"], ["e1"])
    }

    func testHistoryCursorsUseRoomKeyAndUpdateRid() async throws {
        let persistence = TrscLocalSearchPersistence(database: database)
        let engine = await restoredEngine(persistence)
        await engine.saveHistoryDepth(roomId: "!r2", token: "t2", reachedStart: false)
        await engine.saveHistoryDepth(roomId: "!r3", token: "t3", reachedStart: false)
        persistence.flush()

        let snapshot = persistence.load(
            formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@me:x"
        )
        XCTAssertEqual(snapshot.historyDepth["!r2"]?.token, "t2")
        XCTAssertEqual(snapshot.historyDepth["!r3"]?.token, "t3")

        try database.write { connection in
            try connection.run("INSERT INTO room (rid, room_id) VALUES (2, '!r2')", bind: nil)
        }
        let rid = database.readValue {
            $0.scalarInt("SELECT rid FROM trsc_search_history WHERE room_id = '!r2'")
        }
        XCTAssertEqual(rid, 2)
    }

    func testResetFailureBlocksSQLReadsUntilRecovery() async throws {
        let material = try sandbox.material()
        let oldPersistence = TrscLocalSearchPersistence(database: database)
        let initial = oldPersistence.load(
            formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@old:x"
        )
        let oldEngine = TrscLocalSearchEngine(persistence: oldPersistence)
        await oldEngine.restore(
            ownerUserId: "@old:x", rows: initial.rows, tombstones: initial.tombstones,
            historyDepth: initial.historyDepth, historyTouched: initial.historyTouched
        )
        await oldEngine.index(event("e1", body: "alpha"))
        oldPersistence.flush()

        database.close()
        let readOnly = try sandbox.open(material: material, readOnly: true)
        var active: MXSQLiteDatabase? = readOnly
        let persistence = TrscLocalSearchPersistence(databaseProvider: { active })
        let snapshot = persistence.load(
            formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@new:x"
        )
        XCTAssertTrue(snapshot.rows.isEmpty)
        let blocked = persistence.search(
            query: "alpha", kind: .text, joinedRoomIds: ["!r1"], limit: 20, offset: 0,
            roomId: nil, senderId: nil, hiddenBefore: [:], now: futureNow
        )
        XCTAssertNil(blocked)

        readOnly.close()
        database = try sandbox.openWithSchema(material: material)
        active = database
        persistence.flush()

        let after = persistence.load(
            formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@new:x"
        )
        XCTAssertTrue(after.rows.isEmpty)
        let page = persistence.search(
            query: "alpha", kind: .text, joinedRoomIds: ["!r1"], limit: 20, offset: 0,
            roomId: nil, senderId: nil, hiddenBefore: [:], now: futureNow
        )
        XCTAssertTrue(page?.hits.isEmpty ?? false)
    }

    func testTombstoneIsScopedToRoom() async throws {
        let persistence = TrscLocalSearchPersistence(database: database)
        let engine = await restoredEngine(persistence)
        await engine.index(event("e1", body: "alpha"))
        await engine.remove(eventId: "e1", roomId: "!other", ownerUserId: "@me:x")
        persistence.flush()

        let page = persistence.search(
            query: "alpha", kind: .text, joinedRoomIds: ["!r1"], limit: 20, offset: 0,
            roomId: nil, senderId: nil, hiddenBefore: [:], now: futureNow
        )
        XCTAssertEqual(page?.hits.map(\.eventId), ["e1"])
        let snapshot = persistence.load(
            formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: "@me:x"
        )
        XCTAssertTrue(snapshot.tombstones.contains(TrscRoomEventKey(roomId: "!other", eventId: "e1")))
        XCTAssertFalse(snapshot.tombstones.contains(TrscRoomEventKey(roomId: "!r1", eventId: "e1")))
    }
}
