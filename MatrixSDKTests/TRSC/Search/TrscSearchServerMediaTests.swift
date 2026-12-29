//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import XCTest

@testable import MatrixSDK

final class TrscSearchServerMediaTests: XCTestCase {
    private func event(msgType: String, content: [String: Any]) -> [String: Any] {
        [
            "type": "m.room.message",
            "event_id": "$e1",
            "sender": "@a:x",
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
}
