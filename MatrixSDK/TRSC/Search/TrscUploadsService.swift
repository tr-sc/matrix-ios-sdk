//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@MainActor
public final class TrscUploadsService {
    public struct Page: Equatable, Sendable {
        public let hits: [TrscLocalSearchHit]
        public let nextToken: String?
        public let hasMore: Bool

        public init(hits: [TrscLocalSearchHit], nextToken: String?, hasMore: Bool) {
            self.hits = hits
            self.nextToken = nextToken
            self.hasMore = hasMore
        }
    }

    private weak var session: MXSession?

    public init(session: MXSession) {
        self.session = session
    }

    public func uploads(
        roomId: String,
        limit: Int = TrscSearchServerMedia.pageSize,
        since: String? = nil,
        hiddenBefore: UInt64 = 0
    ) async -> Page? {
        guard let session else { return nil }
        if session.room(withRoomId: roomId)?.summary.isEncrypted == true {
            var hits: [TrscLocalSearchHit] = []
            var offset = 0
            let chunk = max(1, limit)
            while true {
                let page = await session.trscLocalSearchService.recent(
                    kind: .any,
                    joinedRoomIds: [roomId],
                    limit: chunk,
                    offset: offset
                )
                if page.scanned == 0 { break }
                hits += page.hits.filter { TrscLocalSearchTypes.attachmentMsgTypes.contains($0.msgType) }
                offset += page.scanned
                if page.hits.isEmpty { break }
            }
            return Page(hits: hits, nextToken: nil, hasMore: false)
        }
        guard let auth = TrscSearchServerMedia.auth(for: session) else { return nil }
        guard let page = await TrscSearchServerMedia.uploadsPage(
            roomId: roomId,
            from: since,
            auth: auth,
            hiddenBefore: hiddenBefore,
            nowMs: TrscSearchRetention.nowMs(),
            limit: limit
        ) else { return nil }
        return Page(hits: page.hits, nextToken: page.next, hasMore: page.next != nil)
    }
}

public extension MXSession {
    @MainActor
    var trscUploadsService: TrscUploadsService {
        TrscUploadsService(session: self)
    }
}
