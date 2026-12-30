//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import XCTest

@testable import MatrixSDK

final class TrscSearchServerMediaTests: XCTestCase {
    private func event(
        id: String = "$e1",
        sender: String = "@a:x",
        msgType: String,
        content: [String: Any]
    ) -> [String: Any] {
        [
            "type": "m.room.message",
            "event_id": id,
            "sender": sender,
            "origin_server_ts": 1_700_000_000_000,
            "content": content,
        ]
    }

    func testUploadHitIncludesFileAndAudio() throws {
        let file = TrscSearchServerMedia.uploadHit(
            from: event(msgType: kMXMessageTypeFile, content: [
                "msgtype": kMXMessageTypeFile,
                "body": "doc.pdf",
                "filename": "doc.pdf",
                "url": "mxc://server/file",
                "info": ["size": 123, "mimetype": "application/pdf"],
            ]),
            roomId: "!r:x", hiddenBefore: 0, nowMs: 1_900_000_000_000
        )
        XCTAssertEqual(file?.msgType, kMXMessageTypeFile)
        XCTAssertEqual(file?.isMedia, false)
        XCTAssertEqual(file?.isAudioContent, false)
        XCTAssertEqual(file?.attachmentUrl, "mxc://server/file")
        XCTAssertEqual(file?.byteSize, 123)

        let audio = TrscSearchServerMedia.uploadHit(
            from: event(msgType: kMXMessageTypeAudio, content: [
                "msgtype": kMXMessageTypeAudio,
                "body": "voice.ogg",
                "url": "mxc://server/audio",
                "org.matrix.msc3245.voice": true,
                "info": ["duration": 5000, "mimetype": "audio/ogg"],
            ]),
            roomId: "!r:x", hiddenBefore: 0, nowMs: 1_900_000_000_000
        )
        XCTAssertEqual(audio?.msgType, kMXMessageTypeAudio)
        XCTAssertEqual(audio?.isMedia, false)
        XCTAssertEqual(audio?.isAudioContent, true)
        XCTAssertEqual(audio?.isVoiceAudio, true)
        XCTAssertEqual(audio?.durationMs, 5000)
        XCTAssertEqual(audio?.attachmentUrl, "mxc://server/audio")
    }

    func testUploadHitRecognizesObjectVoiceMarkerAndAudioFile() {
        let voice = TrscSearchServerMedia.uploadHit(
            from: event(msgType: kMXMessageTypeAudio, content: [
                "msgtype": kMXMessageTypeAudio,
                "body": "voice.ogg",
                "url": "mxc://server/audio",
                "org.matrix.msc3245.voice": ["duration": 5000],
                "info": ["duration": 5000, "mimetype": "audio/ogg"],
            ]),
            roomId: "!r:x", hiddenBefore: 0, nowMs: 1_900_000_000_000
        )
        XCTAssertEqual(voice?.isVoiceAudio, true)

        let file = TrscSearchServerMedia.uploadHit(
            from: event(msgType: kMXMessageTypeFile, content: [
                "msgtype": kMXMessageTypeFile,
                "body": "voice.ogg",
                "filename": "voice.ogg",
                "url": "mxc://server/file",
                "info": ["mimetype": "audio/ogg"],
            ]),
            roomId: "!r:x", hiddenBefore: 0, nowMs: 1_900_000_000_000
        )
        XCTAssertEqual(file?.isAudioContent, true)
        XCTAssertEqual(file?.isVoiceAudio, false)
    }

    func testParseEventsAppliesReplacementToVisibleOriginal() {
        let original = event(id: "$orig", msgType: kMXMessageTypeFile, content: [
            "msgtype": kMXMessageTypeFile,
            "body": "old.pdf",
            "filename": "old.pdf",
            "url": "mxc://server/old",
            "info": ["mimetype": "application/pdf"],
        ])
        let edit = event(id: "$edit", msgType: kMXMessageTypeFile, content: [
            "msgtype": kMXMessageTypeFile,
            "body": "new.pdf",
            "filename": "new.pdf",
            "url": "mxc://server/new",
            "m.new_content": [
                "msgtype": kMXMessageTypeFile,
                "body": "new.pdf",
                "filename": "new.pdf",
                "url": "mxc://server/new",
                "info": ["mimetype": "application/pdf"],
            ],
            "m.relates_to": ["rel_type": "m.replace", "event_id": "$orig"],
            "info": ["mimetype": "application/pdf"],
        ])
        let hits = TrscSearchServerMedia.parseEvents([edit, original]) { event in
            TrscSearchServerMedia.uploadHit(
                from: event, roomId: "!r:x", hiddenBefore: 0, nowMs: 1_900_000_000_000
            )
        }
        XCTAssertEqual(hits.map(\.eventId), ["$orig"])
        XCTAssertEqual(hits.first?.fileName, "new.pdf")
        XCTAssertEqual(hits.first?.attachmentUrl, "mxc://server/new")

        let foreignEdit = event(id: "$foreign", sender: "@b:x", msgType: kMXMessageTypeFile, content: [
            "msgtype": kMXMessageTypeFile,
            "body": "foreign.pdf",
            "filename": "foreign.pdf",
            "url": "mxc://server/foreign",
            "m.new_content": [
                "msgtype": kMXMessageTypeFile,
                "body": "foreign.pdf",
                "filename": "foreign.pdf",
                "url": "mxc://server/foreign",
            ],
            "m.relates_to": ["rel_type": "m.replace", "event_id": "$orig"],
        ])
        let foreignHits = TrscSearchServerMedia.parseEvents([foreignEdit, original]) { event in
            TrscSearchServerMedia.uploadHit(
                from: event, roomId: "!r:x", hiddenBefore: 0, nowMs: 1_900_000_000_000
            )
        }
        XCTAssertEqual(foreignHits.first?.fileName, "old.pdf")

        let hiddenHits = TrscSearchServerMedia.parseEvents([edit, original]) { event in
            TrscSearchServerMedia.uploadHit(
                from: event, roomId: "!r:x", hiddenBefore: 1_700_000_000_000,
                nowMs: 1_900_000_000_000
            )
        }
        XCTAssertTrue(hiddenHits.isEmpty)
    }

    func testUploadHitSkipsReplacementEvents() {
        let edit = TrscSearchServerMedia.uploadHit(
            from: event(msgType: kMXMessageTypeFile, content: [
                "msgtype": kMXMessageTypeFile,
                "body": "voice.ogg",
                "filename": "voice.ogg",
                "url": "mxc://server/file",
                "m.new_content": [
                    "msgtype": kMXMessageTypeFile,
                    "body": "voice.ogg",
                    "url": "mxc://server/file",
                ],
                "m.relates_to": ["rel_type": "m.replace", "event_id": "$orig"],
                "info": ["mimetype": "audio/ogg"],
            ]),
            roomId: "!r:x", hiddenBefore: 0, nowMs: 1_900_000_000_000
        )
        XCTAssertNil(edit)
    }
}

@MainActor
final class TrscUploadsServiceLocalTests: XCTestCase {
    private func hit(_ id: String, ts: Int64, type: String) -> TrscLocalSearchHit {
        TrscLocalSearchHit(
            eventId: id,
            roomId: "!r:x",
            originServerTs: ts,
            senderId: "@a:x",
            msgType: type,
            isMedia: TrscLocalSearchTypes.mediaMsgTypes.contains(type),
            body: id,
            mediaUrl: nil,
            fileName: nil
        )
    }

    func testLocalUploadsStopAtLimitAndSkipEmptyPages() async {
        let first = hit("f1", ts: 200, type: kMXMessageTypeFile)
        let second = hit("f2", ts: 100, type: kMXMessageTypeFile)
        var calls = 0
        let hits = await TrscUploadsService.collectLocalHits(limit: 1, hiddenBefore: 0) { _, offset in
            calls += 1
            if offset == 0 { return TrscLocalSearchPage(hits: [], scanned: 1) }
            if offset == 1 { return TrscLocalSearchPage(hits: [first, second], scanned: 2) }
            return .empty
        }
        XCTAssertEqual(hits.map(\.eventId), ["f1"])
        XCTAssertEqual(calls, 2)
    }

    func testLocalUploadsApplyCallHiddenBoundary() async {
        let hidden = hit("old", ts: 100, type: kMXMessageTypeFile)
        let visible = hit("new", ts: 200, type: kMXMessageTypeFile)
        let hits = await TrscUploadsService.collectLocalHits(limit: 1, hiddenBefore: 150) { _, offset in
            offset == 0 ? TrscLocalSearchPage(hits: [hidden, visible], scanned: 2) : .empty
        }
        XCTAssertEqual(hits.map(\.eventId), ["new"])
    }
}
