//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

final class TrscLocalSearchSQLQuery {
    private let database: MXSQLiteDatabase
    private let hasFTS: Bool
    private let chunkSize = 200

    private enum Value {
        case text(String)
        case integer(Int64)
    }

    private struct Filter {
        let joins: String
        let whereClause: String
        let values: [Value]
    }

    init(database: MXSQLiteDatabase, hasFTS: Bool) {
        self.database = database
        self.hasFTS = hasFTS
    }

    func search(
        query: String,
        kind: TrscLocalSearchKind,
        joinedRoomIds: Set<String>,
        limit: Int,
        offset: Int,
        roomId: String?,
        senderId: String?,
        hiddenBefore: [String: Int64],
        now: Int64
    ) -> TrscLocalSearchPage {
        let tokens = TrscLocalSearchText.tokenizeQuery(query)
        guard !tokens.isEmpty || senderId != nil else { return .empty }
        let filter = makeFilter(
            kind: kind, roomId: roomId, senderId: senderId, tokens: tokens,
            hiddenBefore: hiddenBefore, now: now
        )
        return page(
            filter: filter, joinedRoomIds: joinedRoomIds, limit: limit, offset: offset,
            postMatch: Self.postMatch(for: kind)
        )
    }

    func recent(
        kind: TrscLocalSearchKind,
        joinedRoomIds: Set<String>,
        limit: Int,
        offset: Int,
        hiddenBefore: [String: Int64],
        now: Int64
    ) -> TrscLocalSearchPage {
        let filter = makeFilter(
            kind: kind, roomId: nil, senderId: nil, tokens: [],
            hiddenBefore: hiddenBefore, now: now
        )
        return page(
            filter: filter, joinedRoomIds: joinedRoomIds, limit: limit, offset: offset,
            postMatch: Self.postMatch(for: kind)
        )
    }

    func count(
        query: String,
        kind: TrscLocalSearchKind,
        roomId: String?,
        senderId: String?,
        hiddenBefore: [String: Int64],
        now: Int64
    ) -> Int {
        let tokens = TrscLocalSearchText.tokenizeQuery(query)
        guard !tokens.isEmpty || senderId != nil else { return 0 }
        let filter = makeFilter(
            kind: kind, roomId: roomId, senderId: senderId, tokens: tokens,
            hiddenBefore: hiddenBefore, now: now
        )
        return count(filter, postMatch: Self.postMatch(for: kind))
    }

    func roomMatches(
        roomId: String,
        query: String,
        sender: String?,
        limit: Int,
        hiddenBefore: [String: Int64],
        now: Int64
    ) -> TrscLocalRoomMatches {
        let tokens = TrscLocalSearchText.tokenizeChatQuery(query)
        guard !tokens.isEmpty || sender != nil else { return .empty }
        let hashtags = tokens.filter { $0.hasPrefix("#") }
        let needles = tokens.map { $0.replacingOccurrences(of: "#", with: "") }
        let filter = makeFilter(
            kind: .any, roomId: roomId, senderId: sender, tokens: needles,
            hiddenBefore: hiddenBefore, now: now
        )
        guard !hashtags.isEmpty else {
            let total = count(filter)
            let hits = fetchHits(filter: filter, limit: limit, offset: 0)
            return TrscLocalRoomMatches(
                eventIds: hits.map(\.eventId),
                timestamps: hits.map(\.originServerTs),
                total: total
            )
        }
        var ids: [String] = []
        var stamps: [Int64] = []
        var total = 0
        var offset = 0
        while true {
            let rows = fetchHits(filter: filter, limit: chunkSize, offset: offset)
            if rows.isEmpty { break }
            offset += rows.count
            for hit in rows {
                guard TrscLocalSearchText.satisfiesHashtags(body: hit.body, tokens: hashtags) else { continue }
                total += 1
                if ids.count < limit {
                    ids.append(hit.eventId)
                    stamps.append(hit.originServerTs)
                }
            }
            if rows.count < chunkSize { break }
        }
        return TrscLocalRoomMatches(eventIds: ids, timestamps: stamps, total: total)
    }

    private static func postMatch(for kind: TrscLocalSearchKind) -> ((TrscLocalSearchHit) -> Bool)? {
        guard kind == .links else { return nil }
        return { TrscSearchLink.first(in: $0.body) != nil }
    }

    private func page(
        filter: Filter,
        joinedRoomIds: Set<String>,
        limit: Int,
        offset: Int,
        postMatch: ((TrscLocalSearchHit) -> Bool)? = nil
    ) -> TrscLocalSearchPage {
        guard limit > 0 else { return .empty }
        var hits: [TrscLocalSearchHit] = []
        hits.reserveCapacity(limit)
        var scanned = 0
        var sqlOffset = max(0, offset)
        while scanned < limit {
            let rows = fetchHits(filter: filter, limit: chunkSize, offset: sqlOffset)
            if rows.isEmpty { break }
            sqlOffset += rows.count
            for hit in rows {
                if let postMatch, !postMatch(hit) { continue }
                if scanned == limit { break }
                scanned += 1
                if joinedRoomIds.contains(hit.roomId) { hits.append(hit) }
            }
            if rows.count < chunkSize { break }
        }
        return TrscLocalSearchPage(hits: hits, scanned: scanned)
    }

    private func makeFilter(
        kind: TrscLocalSearchKind,
        roomId: String?,
        senderId: String?,
        tokens: [String],
        hiddenBefore: [String: Int64],
        now: Int64
    ) -> Filter {
        var clauses: [String] = []
        var values: [Value] = []
        var joins = ""

        func add(_ clause: String, _ value: Value?) {
            clauses.append(clause)
            if let value { values.append(value) }
        }

        switch kind {
        case .text:
            add("s.msg_type NOT IN (?, ?)", nil)
            values.append(.text(kMXMessageTypeImage))
            values.append(.text(kMXMessageTypeVideo))
        case .media:
            add("s.msg_type IN (?, ?)", nil)
            values.append(.text(kMXMessageTypeImage))
            values.append(.text(kMXMessageTypeVideo))
        case .files:
            add("s.msg_type = ?", .text(kMXMessageTypeFile))
        case .audio:
            add("s.msg_type = ?", .text(kMXMessageTypeAudio))
        case .audioAndFiles:
            add("s.msg_type IN (?, ?)", nil)
            values.append(.text(kMXMessageTypeAudio))
            values.append(.text(kMXMessageTypeFile))
        case .links:
            add("s.msg_type IN (?, ?, ?)", nil)
            values.append(.text(kMXMessageTypeText))
            values.append(.text(kMXMessageTypeNotice))
            values.append(.text(kMXMessageTypeEmote))
            add("(s.body LIKE ? OR s.body LIKE ?)", nil)
            values.append(.text("%http://%_"))
            values.append(.text("%https://%_"))
        case .any:
            break
        }

        if let roomId { add("s.room_id = ?", .text(roomId)) }
        if let senderId { add("s.sender = ?", .text(senderId)) }
        add("(s.expires_at IS NULL OR s.expires_at = 0 OR s.expires_at > ?)", .integer(now))
        for (room, mark) in hiddenBefore.sorted(by: { $0.key < $1.key }) where mark > 0 {
            add("NOT (s.room_id = ? AND s.ts <= ?)", nil)
            values.append(.text(room))
            values.append(.integer(mark))
        }

        if !tokens.isEmpty {
            if hasFTS {
                joins = " JOIN trsc_search_fts ON trsc_search_fts.rowid = s.rowid"
                let match = tokens.map { $0 + "*" }.joined(separator: " AND ")
                add("trsc_search_fts MATCH ?", .text(match))
            } else {
                for token in tokens {
                    add("s.norm_body LIKE ?", .text("% " + token + "%"))
                }
            }
        }

        return Filter(joins: joins, whereClause: clauses.joined(separator: " AND "), values: values)
    }

    private func bind(_ values: [Value]) -> (MXSQLiteStatement) -> Void {
        { statement in
            for (index, value) in values.enumerated() {
                switch value {
                case .text(let text):
                    statement.bindText(text, at: Int32(index + 1))
                case .integer(let integer):
                    statement.bindInt64(integer, at: Int32(index + 1))
                }
            }
        }
    }

    private func fetchHits(filter: Filter, limit: Int, offset: Int) -> [TrscLocalSearchHit] {
        guard limit > 0 else { return [] }
        var values = filter.values
        values.append(.integer(Int64(limit)))
        values.append(.integer(Int64(max(0, offset))))
        let sql = "SELECT s.event_id, s.room_id, s.ts, s.sender, s.msg_type, s.body, s.media_url, s.file_name, "
            + "s.byte_size, s.duration_ms, s.is_voice, s.is_audio, s.attachment_url, s.mime_type "
            + "FROM trsc_search s\(filter.joins) WHERE \(filter.whereClause) "
            + "ORDER BY s.ts DESC, s.event_id DESC LIMIT ? OFFSET ?"
        let rows = database.read { connection -> Any? in
            try? connection.query(sql, bind: self.bind(values)) { statement -> Any? in
                guard let eventId = statement.text(at: 0), let roomId = statement.text(at: 1) else { return nil }
                let msgType = statement.text(at: 4) ?? ""
                return TrscLocalSearchHit(
                    eventId: eventId,
                    roomId: roomId,
                    originServerTs: statement.int64(at: 2),
                    senderId: statement.text(at: 3) ?? "",
                    msgType: msgType,
                    isMedia: TrscLocalSearchTypes.mediaMsgTypes.contains(msgType),
                    body: statement.text(at: 5) ?? "",
                    mediaUrl: statement.text(at: 6),
                    fileName: statement.text(at: 7),
                    byteSize: statement.isNull(at: 8) ? nil : statement.int64(at: 8),
                    durationMs: statement.isNull(at: 9) ? nil : statement.int64(at: 9),
                    isVoiceAudio: statement.int64(at: 10) != 0,
                    isAudioContent: statement.int64(at: 11) != 0,
                    attachmentUrl: statement.text(at: 12),
                    mimeType: statement.text(at: 13)
                )
            }
        }
        return (rows as? [TrscLocalSearchHit]) ?? []
    }

    private func count(
        _ filter: Filter,
        postMatch: ((TrscLocalSearchHit) -> Bool)? = nil
    ) -> Int {
        if let postMatch {
            var total = 0
            var offset = 0
            while true {
                let rows = fetchHits(filter: filter, limit: chunkSize, offset: offset)
                if rows.isEmpty { break }
                offset += rows.count
                total += rows.filter(postMatch).count
                if rows.count < chunkSize { break }
            }
            return total
        }
        let sql = "SELECT count(*) FROM trsc_search s\(filter.joins) WHERE \(filter.whereClause)"
        let result = database.read { connection -> Any? in
            try? connection.query(sql, bind: self.bind(filter.values), row: { statement -> Any? in
                NSNumber(value: statement.int64(at: 0))
            })
        }
        return ((result as? [NSNumber])?.first?.intValue) ?? 0
    }
}
