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
            let hits = await Self.collectLocalHits(limit: limit, hiddenBefore: hiddenBefore) { chunk, offset in
                await session.trscLocalSearchService.recent(
                    kind: .any,
                    joinedRoomIds: [roomId],
                    limit: chunk,
                    offset: offset
                )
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

    static func collectLocalHits(
        limit: Int,
        hiddenBefore: UInt64,
        fetch: (_ limit: Int, _ offset: Int) async -> TrscLocalSearchPage
    ) async -> [TrscLocalSearchHit] {
        guard limit > 0 else { return [] }
        let chunk = max(1, limit)
        var hits: [TrscLocalSearchHit] = []
        var offset = 0
        while hits.count < limit {
            let page = await fetch(chunk, offset)
            if page.scanned == 0 { break }
            offset += page.scanned
            for hit in page.hits {
                guard TrscLocalSearchTypes.attachmentMsgTypes.contains(hit.msgType) else { continue }
                if hiddenBefore > 0, UInt64(max(0, hit.originServerTs)) <= hiddenBefore { continue }
                hits.append(hit)
                if hits.count == limit { break }
            }
        }
        return hits
    }
}

public extension MXSession {
    @MainActor
    var trscUploadsService: TrscUploadsService {
        TrscUploadsService(session: self)
    }
}
