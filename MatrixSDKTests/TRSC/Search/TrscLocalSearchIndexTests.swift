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
        replaces: String? = nil
    ) -> TrscIndexableEvent {
        TrscIndexableEvent(
            eventId: id, roomId: room, originServerTs: ts, senderId: "@a:x",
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
        var expired = event("e1", ts: 1, body: "исчезающее")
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
        let readded = await index.index(expired)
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
