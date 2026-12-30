//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: AGPL-3.0-only
//

import XCTest

@testable import MatrixSDK

final class TrscLocalSearchIndexTests: XCTestCase {
    private var index: TrscLocalSearchEngine!

    override func setUp() async throws {
        TrscIndexableText.transform = nil
        TrscIndexableText.captionTransform = nil
        index = TrscLocalSearchEngine(persistence: nil)
        await index.prepare(ownerUserId: "@tester:example.org")
    }

    override func tearDown() {
        TrscIndexableText.transform = nil
        TrscIndexableText.captionTransform = nil
    }

    private func event(
        _ id: String,
        room: String = "!r1",
        ts: Int64,
        type: String = kMXMessageTypeText,
        body: String,
        mediaUrl: String? = nil,
        replaces: String? = nil,
        sender: String = "@a:x"
    ) -> TrscIndexableEvent {
        TrscIndexableEvent(
            eventId: id, roomId: room, originServerTs: ts, senderId: sender,
            msgType: type, body: body, mediaUrl: mediaUrl,
            fileName: TrscLocalSearchTypes.mediaMsgTypes.contains(type) ? body : nil,
            replacesEventId: replaces
        )
    }

    private func search(
        _ query: String,
        kind: TrscLocalSearchKind = .text,
        joined: Set<String> = ["!r1"],
        limit: Int = 20,
        offset: Int = 0,
        matchHashtags: Bool = false
    ) async -> TrscLocalSearchPage {
        await index.search(
            query: query, kind: kind, joinedRoomIds: joined, limit: limit, offset: offset,
            matchHashtags: matchHashtags
        )
    }

    func testNormalizeWrapsAndCollapsesSeparators() {
        XCTAssertEqual(TrscLocalSearchText.normalizeForIndex("Привет,   мир!"), " привет мир ")
    }

    func testNormalizeDropsCombiningMarksInsteadOfSplitting() {
        XCTAssertEqual(TrscLocalSearchText.normalizeForIndex("тайга"), " таига ")
        XCTAssertEqual(TrscLocalSearchText.normalizeForIndex("ёлка"), " елка ")
    }

    func testTokenizeSplitsAndDropsEmpty() {
        XCTAssertEqual(TrscLocalSearchText.tokenizeQuery("прив, мир"), ["прив", "мир"])
        XCTAssertTrue(TrscLocalSearchText.tokenizeQuery("  --  ").isEmpty)
    }

    func testMatchesWordPrefixNotSubstring() async {
        await index.index(event("e1", ts: 10, body: "Иванов Пётр"))
        let hit = await search("Ив")
        XCTAssertEqual(hit.hits.map(\.eventId), ["e1"])
        let miss = await search("ван")
        XCTAssertTrue(miss.hits.isEmpty)
    }

    func testAllTokensMustMatch() async {
        await index.index(event("e1", ts: 10, body: "красная машина"))
        await index.index(event("e2", ts: 11, body: "красный дом"))
        let page = await search("крас маш")
        XCTAssertEqual(page.hits.map(\.eventId), ["e1"])
    }

    func testQueryOfOnlySeparatorsReturnsNothing() async {
        await index.index(event("e1", ts: 10, body: "что угодно"))
        let page = await search("  ,,  ")
        XCTAssertTrue(page.hits.isEmpty)
        XCTAssertEqual(page.scanned, 0)
    }

    func testEditRewritesOriginalRowAndKeepsTimestamp() async {
        await index.index(event("e1", ts: 10, body: "до правки"))
        await index.index(event("e2", ts: 99, body: "после правки", replaces: "e1"))
        let old = await search("до")
        XCTAssertTrue(old.hits.isEmpty, "старый текст больше не находится")
        let new = await search("после")
        XCTAssertEqual(new.hits.map(\.eventId), ["e1"], "строка осталась за оригиналом")
        XCTAssertEqual(new.hits.first?.originServerTs, 10, "правка не поднимает время")
    }

    func testRedactionRemovesRow() async {
        await index.index(event("e1", ts: 10, body: "удаляемое"))
        await index.remove(eventId: "e1")
        let page = await search("удал")
        XCTAssertTrue(page.hits.isEmpty)
    }

    func testKindSeparatesTextFromMedia() async {
        await index.index(event("t1", ts: 10, body: "отчёт"))
        await index.index(event("m1", ts: 11, type: kMXMessageTypeImage, body: "отчёт.jpg"))
        let text = await search("отч", kind: .text)
        XCTAssertEqual(text.hits.map(\.eventId), ["t1"])
        let media = await search("отч", kind: .media)
        XCTAssertEqual(media.hits.map(\.eventId), ["m1"])
        XCTAssertEqual(media.hits.first?.isMedia, true)
    }

    func testFilesAndAudioAreMessagesNotMedia() async {
        await index.index(event("f1", ts: 10, type: kMXMessageTypeFile, body: "отчёт.pdf"))
        await index.index(event("a1", ts: 11, type: kMXMessageTypeAudio, body: "voice.ogg"))
        let media = await search("отч", kind: .media)
        XCTAssertTrue(media.hits.isEmpty)
        let text = await search("отч", kind: .text)
        XCTAssertEqual(text.hits.map(\.eventId), ["f1"])
        let recent = await index.recentMedia(joinedRoomIds: ["!r1"], limit: 10, offset: 0)
        XCTAssertTrue(recent.hits.isEmpty)
    }

    func testRecentMediaOrdersByTimeDescending() async {
        await index.index(event("m1", ts: 10, type: kMXMessageTypeImage, body: "a.jpg"))
        await index.index(event("m2", ts: 20, type: kMXMessageTypeImage, body: "b.jpg"))
        let page = await index.recentMedia(joinedRoomIds: ["!r1"], limit: 10, offset: 0)
        XCTAssertEqual(page.hits.map(\.eventId), ["m2", "m1"])
    }

    func testLeftRoomIsFilteredButCountsAsScanned() async {
        await index.index(event("e1", room: "!left", ts: 30, body: "тест"))
        await index.index(event("e2", room: "!r1", ts: 20, body: "тест"))
        let page = await search("тест", joined: ["!r1"], limit: 2)
        XCTAssertEqual(page.hits.map(\.eventId), ["e2"], "покинутая комната не показывается")
        XCTAssertEqual(page.scanned, 2, "но курсор двигается по просмотренному")
    }

    func testCountDoesNotFilterLeftRooms() async {
        await index.index(event("e1", room: "!left", ts: 1, body: "тест"))
        await index.index(event("e2", room: "!r1", ts: 2, body: "тест"))
        let count = await index.count(query: "тест", kind: .text)
        XCTAssertEqual(count, 2)
    }

    func testOffsetSkipsScannedRows() async {
        for i in 0..<5 {
            await index.index(event("e\(i)", ts: Int64(i), body: "тест \(i)"))
        }
        let first = await search("тест", limit: 2)
        XCTAssertEqual(first.hits.map(\.eventId), ["e4", "e3"])
        let second = await search("тест", limit: 2, offset: first.scanned)
        XCTAssertEqual(second.hits.map(\.eventId), ["e2", "e1"])
    }

    func testPurgeRoomsOutsideDropsForeignRows() async {
        await index.index(event("e1", room: "!keep", ts: 1, body: "тест"))
        await index.index(event("e2", room: "!gone", ts: 2, body: "тест"))
        await index.purgeRoomsOutside(["!keep"])
        let page = await search("тест", joined: ["!keep", "!gone"])
        XCTAssertEqual(page.hits.map(\.eventId), ["e1"])
    }

    func testPrepareForAnotherUserDropsEverything() async {
        await index.index(event("e1", ts: 1, body: "чужая переписка"))
        await index.prepare(ownerUserId: "@another:example.org")
        let count = await index.count
        XCTAssertEqual(count, 0, "смена пользователя не имеет права видеть чужие строки")
    }

    func testUnindexedTypeIsRejected() async {
        let poll = TrscIndexableEvent(
            eventId: "p1", roomId: "!r1", originServerTs: 1, senderId: "@a:x",
            msgType: "m.location", body: "55.7, 37.6", mediaUrl: nil,
            fileName: nil, replacesEventId: nil
        )
        let added = await index.index(poll)
        XCTAssertFalse(added)
    }

    func testPhotoCaptionAndFilenameAreBothSearchable() async {
        await index.index(TrscIndexableEvent(
            eventId: "m1", roomId: "!r1", originServerTs: 1, senderId: "@a:x",
            msgType: kMXMessageTypeImage, body: "Подпись photo.jpg", mediaUrl: "mxc://srv/photo",
            fileName: "photo.jpg", replacesEventId: nil,
            byteSize: 1234, durationMs: nil, isVoiceAudio: false, isAudioContent: false,
            attachmentUrl: "mxc://srv/photo", mimeType: "image/jpeg"
        ))
        let captionPage = await search("подп", kind: .media)
        XCTAssertEqual(captionPage.hits.map(\.eventId), ["m1"])
        let filePage = await search("photo", kind: .media)
        XCTAssertEqual(filePage.hits.map(\.eventId), ["m1"])
        let hit = await index.rows(forEventIds: ["m1"]).first
        XCTAssertEqual(hit?.byteSize, 1234)
        XCTAssertEqual(hit?.mediaUrl, "mxc://srv/photo")
        XCTAssertEqual(hit?.attachmentUrl, "mxc://srv/photo")
        XCTAssertEqual(hit?.mimeType, "image/jpeg")
    }

    func testLinksKindFindsOnlyMessagesWithURL() async {
        await index.index(event("l1", ts: 1, body: "Смотри https://example.com/a"))
        await index.index(event("l2", ts: 2, body: "ССЫЛКА без адреса"))
        let page = await index.recent(kind: .links, joinedRoomIds: ["!r1"], limit: 20, offset: 0)
        XCTAssertEqual(page.hits.map(\.eventId), ["l1"])
    }

    func testHashtagMustFollowHashInSource() async {
        await index.index(event("h1", ts: 1, body: "тег #тег"))
        await index.index(event("h2", ts: 2, body: "тег"))
        let page = await search("#тег", matchHashtags: true)
        XCTAssertEqual(page.hits.map(\.eventId), ["h1"])
        XCTAssertEqual(page.scanned, 2, "не прошедшие хештег входят в scanned")
    }

    func testExpiredAndHiddenRowsAreNotReturned() async {
        var expired = event("e1", ts: 7, body: "исчезающее")
        expired.expiresAtMs = 10
        await index.index(expired)
        await index.index(event("e2", ts: 5, body: "скрытое"))
        await index.index(event("e3", ts: 6, body: "видимое"))
        await index.setHiddenBefore(["!r1": 5])
        let page = await search("исчез")
        XCTAssertTrue(page.hits.isEmpty)
        let hidden = await search("скрытое")
        XCTAssertTrue(hidden.hits.isEmpty)
        let visible = await search("видимое")
        XCTAssertEqual(visible.hits.map(\.eventId), ["e3"])
        let purged = await index.purgeExpired(now: 10)
        XCTAssertEqual(purged, 1)
        var revived = event("e1", ts: 7, body: "исчезающее")
        revived.expiresAtMs = nil
        let readded = await index.index(revived)
        XCTAssertFalse(readded)
    }

    func testHiddenEventIsRejectedAtIndex() async {
        await index.setHiddenBefore(["!r1": 5])
        let added = await index.index(event("e1", ts: 1, body: "скрытое"))
        XCTAssertFalse(added)
    }

    func testEncryptedRedactionTargetIsResolved() {
        let event = MXEvent(fromJSON: [
            "type": "m.room.encrypted",
            "event_id": "$red",
            "room_id": "!r1",
            "sender": "@a:x",
            "origin_server_ts": 1_000,
            "content": ["algorithm": "m.megolm.v1.aes-sha2", "ciphertext": "test"],
        ])!
        let result = MXEventDecryptionResult()
        result.clearEvent = [
            "type": "m.room.redaction",
            "redacts": "$orig",
            "content": [:],
        ]
        event.setClearData(result)
        XCTAssertEqual(TrscIndexableEvent.redactionTarget(from: event), "$orig")
    }

    func testEncryptedEventClearPayloadIsIndexed() {
        let event = MXEvent(fromJSON: [
            "type": "m.room.encrypted",
            "event_id": "$enc",
            "room_id": "!r1",
            "sender": "@a:x",
            "origin_server_ts": 1_000,
            "content": ["algorithm": "m.megolm.v1.aes-sha2", "ciphertext": "test"],
        ])!
        let result = MXEventDecryptionResult()
        result.clearEvent = [
            "type": "m.room.message",
            "content": ["msgtype": "m.text", "body": "секретное слово"],
        ]
        event.setClearData(result)
        let indexable = TrscIndexableEvent(event: event)
        XCTAssertEqual(indexable?.body, "секретное слово")
    }

    func testHiddenOriginalDoesNotResurrectThroughEdit() async {
        await index.setHiddenBefore(["!r1": 150])
        let edit = event("e2", ts: 200, body: "скрытое сообщение", replaces: "e1")
        let deferred = await index.index(edit)
        XCTAssertFalse(deferred)
        let hidden = await index.index(event("e1", ts: 100, body: "оригинал"))
        XCTAssertFalse(hidden)
        let page = await search("скрытое")
        XCTAssertTrue(page.hits.isEmpty)
    }

    func testDeferredEditAppliesWhenOriginalArrives() async {
        let expiry = Int64(Date().timeIntervalSince1970 * 1000) + 60_000
        var original = event("e1", ts: 100, body: "старый текст")
        original.expiresAtMs = expiry
        let edit = event("e2", ts: 200, body: "новый текст", replaces: "e1")
        let deferred = await index.index(edit)
        XCTAssertFalse(deferred)
        let added = await index.index(original)
        XCTAssertTrue(added)
        let page = await search("новый")
        XCTAssertEqual(page.hits.map(\.eventId), ["e1"])
        XCTAssertEqual(page.hits.first?.originServerTs, 100)
        let old = await search("старый")
        XCTAssertTrue(old.hits.isEmpty)
        let purged = await index.purgeExpired(now: expiry + 1)
        XCTAssertEqual(purged, 1)
    }

    func testEditOfExpiredOriginalIsRejected() async {
        var original = event("e1", ts: 1, body: "истёкшее сообщение")
        original.expiresAtMs = 1
        await index.index(original)
        let edit = event("e2", ts: 2, body: "новая правка", replaces: "e1")
        let added = await index.index(edit)
        XCTAssertFalse(added)
        let page = await search("новая")
        XCTAssertTrue(page.hits.isEmpty)
    }

    func testEditFromAnotherSenderIsRejected() async {
        let original = event("e1", ts: 100, body: "исходный текст")
        let foreign = event("e2", ts: 200, body: "чужой текст", replaces: "e1", sender: "@b:x")
        let deferred = await index.index(foreign)
        XCTAssertFalse(deferred)
        let added = await index.index(original)
        XCTAssertTrue(added)
        let foreignPage = await search("чужой")
        XCTAssertTrue(foreignPage.hits.isEmpty)
        let immediateForeign = event(
            "e3", ts: 300, body: "ещё чужой", replaces: "e1", sender: "@b:x"
        )
        let immediateAdded = await index.index(immediateForeign)
        XCTAssertFalse(immediateAdded)
        let page = await search("исходный")
        XCTAssertEqual(page.hits.map(\.eventId), ["e1"])
    }

    func testEditOfUnindexedTypeIsNotApplied() async {
        let original = TrscIndexableEvent(
            eventId: "p1", roomId: "!r1", originServerTs: 100, senderId: "@a:x",
            msgType: "m.location", body: "55.7, 37.6", mediaUrl: nil, fileName: nil,
            replacesEventId: nil
        )
        let edit = event("e2", ts: 200, body: "правка", replaces: "p1")
        let deferred = await index.index(edit)
        XCTAssertFalse(deferred)
        let added = await index.index(original)
        XCTAssertFalse(added)
        let page = await search("правка")
        XCTAssertTrue(page.hits.isEmpty)
    }

    func testRemovalIsScopedToRoom() async {
        await index.index(event("e1", room: "!r1", ts: 1, body: "чужое"))
        await index.remove(eventId: "e1", roomId: "!r2")
        let page = await search("чужое", joined: ["!r1"])
        XCTAssertEqual(page.hits.map(\.eventId), ["e1"])
        let otherRoom = await index.index(event("e1", room: "!r2", ts: 2, body: "другое"))
        XCTAssertFalse(otherRoom)
        let other = await search("другое", joined: ["!r2"])
        XCTAssertTrue(other.hits.isEmpty)
    }

    func testRoomRowLimitEvictsOldest() async {
        await index.setRowLimits(room: 2, total: 10)
        await index.index(event("e1", ts: 1, body: "текст один"))
        await index.index(event("e2", ts: 2, body: "текст два"))
        await index.index(event("e3", ts: 3, body: "текст три"))
        let page = await search("текст", limit: 10)
        XCTAssertEqual(Set(page.hits.map(\.eventId)), ["e2", "e3"])
    }

    func testTotalRowLimitEvictsOldestAcrossRooms() async {
        await index.setRowLimits(room: 10, total: 2)
        await index.index(event("e1", room: "!r1", ts: 1, body: "текст один"))
        await index.index(event("e2", room: "!r1", ts: 2, body: "текст два"))
        await index.index(event("e3", room: "!r1", ts: 3, body: "текст три"))
        let page = await search("текст", joined: ["!r1"], limit: 10)
        XCTAssertEqual(Set(page.hits.map(\.eventId)), ["e2", "e3"])
    }

    func testViewOnceInOuterContentIsNotIndexed() {
        let event = MXEvent(fromJSON: [
            "type": "m.room.message",
            "event_id": "$once-edit",
            "room_id": "!r1",
            "sender": "@a:x",
            "origin_server_ts": 1_000,
            "content": [
                "msgtype": "m.image",
                "body": "photo.jpg",
                "tr.sc.view_once": true,
                "m.new_content": [
                    "msgtype": "m.image",
                    "body": "photo.jpg",
                    "url": "mxc://srv/photo",
                ],
                "m.relates_to": ["rel_type": "m.replace", "event_id": "$orig"],
            ],
        ])!
        XCTAssertNil(TrscIndexableEvent(event: event))
    }

    func testHistoryRowsHaveSeparateQuotaFromRoomLimit() async {
        await index.setRowLimits(room: 2, total: 100)
        await index.setHistoryLimits(room: 10, total: 100)
        await index.index(event("e1", ts: 3, body: "текст один"))
        await index.index(event("e2", ts: 2, body: "текст два"))
        let added = await index.indexHistory(event("e3", ts: 1, body: "текст три"))
        XCTAssertTrue(added)
        let page = await search("текст", limit: 10)
        XCTAssertEqual(Set(page.hits.map(\.eventId)), ["e1", "e2", "e3"])
    }

    func testRegularRowCountAndCursorIgnoreHistory() async {
        await index.setRowLimits(room: 10, total: 100)
        await index.setHistoryLimits(room: 10, total: 100)
        await index.index(event("e1", ts: 10, body: "обычное"))
        await index.indexHistory(event("h1", ts: 5, body: "история"))
        let count = await index.regularRowCount(roomId: "!r1")
        XCTAssertEqual(count, 1)
        let cursor = await index.regularCursorEvents(roomId: "!r1")
        XCTAssertEqual(cursor.oldest?.eventId, "e1")
        XCTAssertEqual(cursor.newest?.eventId, "e1")
    }

    func testIndexHistoryDoesNotConvertExistingRegularRow() async {
        await index.setHistoryLimits(room: 1, total: 10)
        await index.index(event("e1", ts: 2, body: "обычное"))
        let same = await index.indexHistory(event("e1", ts: 2, body: "обычное"))
        XCTAssertFalse(same)
        let history = await index.indexHistory(event("h1", ts: 1, body: "история"))
        XCTAssertTrue(history)
        let regularCount = await index.regularRowCount(roomId: "!r1")
        XCTAssertEqual(regularCount, 1)
        let rejected = await index.indexResult(event("h2", ts: 0, body: "ещё история"), history: true)
        XCTAssertFalse(rejected.indexed)
        XCTAssertTrue(rejected.limitReached)
    }

    func testHistoryLimitSignalsCapacityWithoutEvicting() async {
        await index.setHistoryLimits(room: 1, total: 10)
        let first = await index.indexHistory(event("h1", ts: 2, body: "первое"))
        XCTAssertTrue(first)
        let result = await index.indexResult(event("h2", ts: 1, body: "второе"), history: true)
        XCTAssertFalse(result.indexed)
        XCTAssertTrue(result.limitReached)
        let page = await search("первое")
        XCTAssertEqual(page.hits.map(\.eventId), ["h1"])
    }

    func testTotalLimitSignalsCapacityForOlderRow() async {
        await index.setRowLimits(room: 10, total: 2)
        await index.index(event("e1", ts: 2, body: "текст два"))
        await index.index(event("e2", ts: 3, body: "текст три"))
        let result = await index.indexResult(event("e3", ts: 1, body: "текст один"))
        XCTAssertFalse(result.indexed)
        XCTAssertTrue(result.limitReached)
    }

    func testAuthorEditSurvivesForeignEditBeforeOriginal() async {
        let author = event(
            "e-author", ts: 10, body: "авторский текст", replaces: "e1", sender: "@a:x"
        )
        let foreign = event(
            "e-foreign", ts: 20, body: "чужой текст", replaces: "e1", sender: "@b:x"
        )
        let original = event("e1", ts: 5, body: "исходный текст", sender: "@a:x")
        let authorAdded = await index.index(author)
        let foreignAdded = await index.index(foreign)
        let originalAdded = await index.index(original)
        XCTAssertFalse(authorAdded)
        XCTAssertFalse(foreignAdded)
        XCTAssertTrue(originalAdded)
        let page = await search("авторский")
        XCTAssertEqual(page.hits.map(\.eventId), ["e1"])
        let foreignPage = await search("чужой")
        XCTAssertTrue(foreignPage.hits.isEmpty)
    }

    func testRemovingEditWithoutRoomUsesOriginalRoom() async {
        await index.index(event("e1", ts: 1, body: "исходный текст"))
        let edit = event("e2", ts: 2, body: "новый текст", replaces: "e1")
        await index.index(edit)
        await index.remove(eventId: "e2")
        let restored = await search("исходный")
        XCTAssertEqual(restored.hits.map(\.eventId), ["e1"])
        let readded = await index.index(edit)
        XCTAssertFalse(readded)
    }

    func testRemovingSameEventIdInAnotherRoomKeepsDeferredEdit() async {
        let edit = event("e-shared", room: "!r1", ts: 2, body: "новый текст", replaces: "e1")
        let deferred = await index.index(edit)
        XCTAssertFalse(deferred)
        await index.remove(eventId: "e-shared", roomId: "!r2")
        let original = event("e1", room: "!r1", ts: 1, body: "исходный текст")
        let added = await index.index(original)
        XCTAssertTrue(added)
        let page = await search("новый", joined: ["!r1"])
        XCTAssertEqual(page.hits.map(\.eventId), ["e1"])
    }

    func testRemovingEditRestoresOriginalAttachmentMetadata() async {
        await index.index(event("e1", ts: 1, type: kMXMessageTypeFile, body: "doc.pdf"))
        let edit = TrscIndexableEvent(
            eventId: "e2", roomId: "!r1", originServerTs: 2, senderId: "@a:x",
            msgType: kMXMessageTypeFile, body: "doc.pdf", mediaUrl: nil, fileName: "doc.pdf",
            replacesEventId: "e1", byteSize: 123, attachmentUrl: "mxc://srv/new",
            mimeType: "application/pdf"
        )
        await index.index(edit)
        let edited = await index.rows(forEventIds: ["e1"]).first
        XCTAssertEqual(edited?.attachmentUrl, "mxc://srv/new")
        await index.remove(eventId: "e2", roomId: "!r1")
        let restored = await index.rows(forEventIds: ["e1"]).first
        XCTAssertNil(restored?.attachmentUrl)
        XCTAssertNil(restored?.mimeType)
        XCTAssertNil(restored?.byteSize)
    }

    func testViewOnceMediaIsNotIndexed() {
        let event = MXEvent(fromJSON: [
            "type": "m.room.message",
            "event_id": "$once",
            "room_id": "!r1",
            "sender": "@a:x",
            "origin_server_ts": 1_000,
            "content": ["msgtype": "m.image", "body": "photo.jpg", "tr.sc.view_once": true],
        ])!
        XCTAssertNil(TrscIndexableEvent(event: event))
    }
}
