//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

actor TrscLocalSearchEngine {
    static let historyRowsPerRoom = 6000
    static let historyRowsTotal = 20000

    private var rows: [String: TrscSearchIndexRow] = [:]
    private var eventIdsByRoom: [String: Set<String>] = [:]
    private var redactedEventIds: Set<String> = []
    private var editTargetByEventId: [String: String] = [:]
    private var ownerUserId: String?
    private var historyDepth: [String: TrscSearchHistoryDepth] = [:]
    private var historyTouched: [String: Int] = [:]
    private var historyClock = 0
    private var hiddenBefore: [String: Int64] = [:]
    private let persistence: TrscLocalSearchPersisting?

    init(persistence: TrscLocalSearchPersisting?) {
        self.persistence = persistence
    }

    func prepare(ownerUserId: String) {
        if self.ownerUserId != ownerUserId {
            rows.removeAll(keepingCapacity: false)
            eventIdsByRoom.removeAll(keepingCapacity: false)
            redactedEventIds.removeAll(keepingCapacity: false)
            editTargetByEventId.removeAll(keepingCapacity: false)
            historyDepth.removeAll()
            historyTouched.removeAll()
            historyClock = 0
            self.ownerUserId = ownerUserId
            persistence?.clear()
        }
    }

    func restore(
        ownerUserId: String,
        rows: [String: TrscSearchIndexRow],
        tombstones: Set<String>,
        historyDepth: [String: TrscSearchHistoryDepth],
        historyTouched: [String: Int]
    ) {
        self.ownerUserId = ownerUserId
        self.rows = rows
        self.redactedEventIds = tombstones
        self.historyDepth = historyDepth
        self.historyTouched = historyTouched
        self.historyClock = historyTouched.values.max() ?? 0
        eventIdsByRoom.removeAll(keepingCapacity: false)
        editTargetByEventId.removeAll(keepingCapacity: false)
        for (eventId, row) in rows {
            eventIdsByRoom[row.roomId, default: []].insert(eventId)
            if let editEventId = row.editEventId {
                editTargetByEventId[editEventId] = eventId
            }
        }
    }

    func setHiddenBefore(_ marks: [String: Int64]) {
        hiddenBefore = marks.filter { $0.value > 0 }
    }

    var count: Int { rows.count }

    func clear(ifOwnedBy expectedOwner: String? = nil) {
        if let expectedOwner, ownerUserId != expectedOwner { return }
        rows.removeAll(keepingCapacity: false)
        eventIdsByRoom.removeAll(keepingCapacity: false)
        redactedEventIds.removeAll(keepingCapacity: false)
        editTargetByEventId.removeAll(keepingCapacity: false)
        historyDepth.removeAll()
        historyTouched.removeAll()
        historyClock = 0
        ownerUserId = nil
        persistence?.clear()
    }

    func messageCounts(since: Int64) -> [String: Int] {
        let now = Int64(clamping: TrscSearchRetention.nowMs())
        var counts: [String: Int] = [:]
        for row in rows.values
        where row.originServerTs >= since
            && !TrscLocalSearchTypes.mediaMsgTypes.contains(row.msgType)
            && !row.isExpired(now: now)
            && !isHidden(row) {
            counts[row.roomId, default: 0] += 1
        }
        return counts
    }

    @discardableResult
    func index(_ event: TrscIndexableEvent, history: Bool = false, ownerUserId expectedOwner: String? = nil) -> Bool {
        if let expectedOwner, ownerUserId != expectedOwner { return false }
        guard TrscLocalSearchTypes.indexedMsgTypes.contains(event.msgType) else { return false }
        let body = event.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return false }

        if let limit = hiddenBefore[event.roomId], event.originServerTs <= limit { return false }
        let targetId = event.replacesEventId ?? event.eventId
        if redactedEventIds.contains(targetId) || redactedEventIds.contains(event.eventId) { return false }
        let existing = rows[targetId]
        let row: TrscSearchIndexRow
        if event.replacesEventId != nil {
            if let editTs = existing?.editTs, editTs >= event.originServerTs { return false }
            let preservedOriginalBody = existing?.originalBody ?? (existing?.editTs == nil ? existing?.body : nil)
            let preservedOriginalNormalized = existing?.originalNormalizedBody ?? (existing?.editTs == nil ? existing?.normalizedBody : nil)
            let preservedOriginalMsgType = existing?.originalMsgType ?? (existing?.editTs == nil ? existing?.msgType : nil)
            let preservedOriginalMediaUrl = existing?.originalMediaUrl ?? (existing?.editTs == nil ? existing?.mediaUrl : nil)
            let preservedOriginalFileName = existing?.originalFileName ?? (existing?.editTs == nil ? existing?.fileName : nil)
            if let oldEditId = existing?.editEventId, oldEditId != event.eventId {
                editTargetByEventId.removeValue(forKey: oldEditId)
            }
            editTargetByEventId[event.eventId] = targetId
            row = TrscSearchIndexRow(
                roomId: event.roomId,
                originServerTs: existing?.originServerTs ?? event.originServerTs,
                editTs: event.originServerTs,
                editEventId: event.eventId,
                senderId: event.senderId,
                msgType: event.msgType,
                body: body,
                normalizedBody: TrscLocalSearchText.normalizeForIndex(body),
                mediaUrl: event.mediaUrl,
                fileName: event.fileName,
                expiresAtMs: existing?.expiresAtMs,
                originalBody: preservedOriginalBody,
                originalNormalizedBody: preservedOriginalNormalized,
                originalMsgType: preservedOriginalMsgType,
                originalMediaUrl: preservedOriginalMediaUrl,
                originalFileName: preservedOriginalFileName,
                byteSize: existing?.byteSize ?? event.byteSize,
                durationMs: existing?.durationMs ?? event.durationMs,
                isVoiceAudio: existing?.isVoiceAudio ?? event.isVoiceAudio,
                isAudioContent: existing?.isAudioContent ?? event.isAudioContent,
                attachmentUrl: existing?.attachmentUrl ?? event.attachmentUrl,
                mimeType: existing?.mimeType ?? event.mimeType,
                isHistory: existing?.isHistory ?? history
            )
        } else if var edited = existing, edited.editTs != nil {
            edited.originServerTs = event.originServerTs
            edited.expiresAtMs = event.expiresAtMs
            edited.originalBody = body
            edited.originalNormalizedBody = TrscLocalSearchText.normalizeForIndex(body)
            edited.originalMsgType = event.msgType
            edited.originalMediaUrl = event.mediaUrl
            edited.originalFileName = event.fileName
            edited.byteSize = edited.byteSize ?? event.byteSize
            edited.durationMs = edited.durationMs ?? event.durationMs
            edited.isVoiceAudio = edited.isVoiceAudio || event.isVoiceAudio
            edited.isAudioContent = edited.isAudioContent || event.isAudioContent
            edited.attachmentUrl = edited.attachmentUrl ?? event.attachmentUrl
            edited.mimeType = edited.mimeType ?? event.mimeType
            row = edited
        } else {
            row = TrscSearchIndexRow(
                roomId: event.roomId,
                originServerTs: event.originServerTs,
                editTs: nil,
                editEventId: nil,
                senderId: event.senderId,
                msgType: event.msgType,
                body: body,
                normalizedBody: TrscLocalSearchText.normalizeForIndex(body),
                mediaUrl: event.mediaUrl,
                fileName: event.fileName,
                expiresAtMs: event.expiresAtMs,
                byteSize: event.byteSize,
                durationMs: event.durationMs,
                isVoiceAudio: event.isVoiceAudio,
                isAudioContent: event.isAudioContent,
                attachmentUrl: event.attachmentUrl,
                mimeType: event.mimeType,
                isHistory: history
            )
        }
        guard existing != row else { return false }
        rows[targetId] = row
        eventIdsByRoom[event.roomId, default: []].insert(targetId)
        persistence?.upsert(eventId: targetId, row: row)
        return true
    }

    @discardableResult
    func indexHistory(_ event: TrscIndexableEvent, ownerUserId expectedOwner: String? = nil) -> Bool {
        index(event, history: true, ownerUserId: expectedOwner)
    }

    func remove(eventId: String, roomId: String? = nil, ownerUserId expectedOwner: String? = nil) {
        if let expectedOwner, ownerUserId != expectedOwner { return }
        redactedEventIds.insert(eventId)
        if let row = rows.removeValue(forKey: eventId) {
            if let editEventId = row.editEventId {
                editTargetByEventId.removeValue(forKey: editEventId)
            }
            eventIdsByRoom[row.roomId]?.remove(eventId)
            persistence?.delete(eventId: eventId, roomId: row.roomId)
            persistence?.addTombstone(eventId: eventId, roomId: row.roomId)
            return
        }
        persistence?.addTombstone(eventId: eventId, roomId: roomId)
        if let targetId = editTargetByEventId.removeValue(forKey: eventId), var row = rows[targetId], row.editEventId == eventId {
            if let originalBody = row.originalBody, let originalNormalized = row.originalNormalizedBody {
                row.editTs = nil
                row.editEventId = nil
                row.body = originalBody
                row.normalizedBody = originalNormalized
                row.msgType = row.originalMsgType ?? row.msgType
                row.mediaUrl = row.originalMediaUrl
                row.fileName = row.originalFileName
                rows[targetId] = row
                persistence?.upsert(eventId: targetId, row: row)
            } else {
                rows.removeValue(forKey: targetId)
                eventIdsByRoom[row.roomId]?.remove(targetId)
                persistence?.delete(eventId: targetId, roomId: row.roomId)
                persistence?.addTombstone(eventId: targetId, roomId: row.roomId)
            }
        }
    }

    func removeEvents(inRoom roomId: String, throughTs: Int64) {
        guard let ids = eventIdsByRoom[roomId] else { return }
        for id in ids {
            guard let row = rows[id], row.originServerTs <= throughTs else { continue }
            rows[id] = nil
            eventIdsByRoom[roomId]?.remove(id)
            redactedEventIds.insert(id)
        }
        persistence?.removeEvents(inRoom: roomId, throughTs: throughTs)
    }

    func purgeRoomsOutside(_ keepRoomIds: Set<String>) {
        rows = rows.filter { keepRoomIds.contains($0.value.roomId) }
        eventIdsByRoom = eventIdsByRoom.filter { keepRoomIds.contains($0.key) }
        historyDepth = historyDepth.filter { keepRoomIds.contains($0.key) }
        historyTouched = historyTouched.filter { keepRoomIds.contains($0.key) }
        persistence?.purgeRoomsOutside(keepRoomIds)
    }

    func purgeExpired(now: Int64) -> Int {
        let expired = rows.filter { $0.value.isExpired(now: now) }
        guard !expired.isEmpty else { return 0 }
        for (eventId, row) in expired {
            rows.removeValue(forKey: eventId)
            eventIdsByRoom[row.roomId]?.remove(eventId)
            redactedEventIds.insert(eventId)
        }
        persistence?.purgeExpired(now: now)
        return expired.count
    }

    func historyState(roomId: String) -> TrscSearchHistoryDepth {
        historyDepth[roomId] ?? TrscSearchHistoryDepth()
    }

    func saveHistoryDepth(roomId: String, token: String?, reachedStart: Bool) {
        let added = rows.values.filter { $0.roomId == roomId && $0.isHistory }.count
        let depth = TrscSearchHistoryDepth(
            token: token,
            reachedStart: reachedStart,
            isFull: added >= Self.historyRowsPerRoom
        )
        historyDepth[roomId] = depth
        historyClock += 1
        historyTouched[roomId] = historyClock
        persistence?.saveHistoryDepth(roomId: roomId, depth: depth, touched: historyClock)
        enforceHistoryTotal(keeping: roomId)
    }

    private func enforceHistoryTotal(keeping roomId: String) {
        var total = rows.values.reduce(0) { $0 + ($1.isHistory ? 1 : 0) }
        guard total > Self.historyRowsTotal else { return }
        var victims: [(room: String, touched: Int)] = []
        for (room, touched) in historyTouched where room != roomId {
            victims.append((room, touched))
        }
        victims.sort { $0.touched < $1.touched }
        for victim in victims {
            guard total > Self.historyRowsTotal else { break }
            let removed = rows.filter { $0.value.roomId == victim.room && $0.value.isHistory }
            for (eventId, row) in removed {
                rows.removeValue(forKey: eventId)
                eventIdsByRoom[row.roomId]?.remove(eventId)
                persistence?.delete(eventId: eventId, roomId: row.roomId)
            }
            total -= removed.count
            historyDepth[victim.room] = nil
            historyTouched[victim.room] = nil
            persistence?.removeHistory(roomId: victim.room)
        }
    }

    private func isHidden(_ row: TrscSearchIndexRow) -> Bool {
        guard let limit = hiddenBefore[row.roomId] else { return false }
        return row.originServerTs <= limit
    }

    func search(
        query: String,
        kind: TrscLocalSearchKind,
        joinedRoomIds: Set<String>,
        limit: Int,
        offset: Int,
        roomId: String? = nil,
        senderId: String? = nil,
        matchHashtags: Bool = false
    ) -> TrscLocalSearchPage {
        let tokens = matchHashtags
            ? TrscLocalSearchText.tokenizeChatQuery(query)
            : TrscLocalSearchText.tokenizeQuery(query)
        guard !tokens.isEmpty || senderId != nil else { return .empty }
        let needles = tokens.map { " " + $0.replacingOccurrences(of: "#", with: "") }
        let hashtags = tokens.filter { $0.hasPrefix("#") }
        return page(
            kind: kind, joinedRoomIds: joinedRoomIds, limit: limit, offset: offset,
            roomId: roomId, senderId: senderId,
            matches: { row in needles.allSatisfy { row.normalizedBody.contains($0) } },
            postMatch: hashtags.isEmpty ? nil : { row in
                TrscLocalSearchText.satisfiesHashtags(body: row.body, tokens: hashtags)
            }
        )
    }

    func count(
        query: String,
        kind: TrscLocalSearchKind,
        roomId: String? = nil,
        senderId: String? = nil,
        matchHashtags: Bool = false
    ) -> Int {
        let tokens = matchHashtags
            ? TrscLocalSearchText.tokenizeChatQuery(query)
            : TrscLocalSearchText.tokenizeQuery(query)
        guard !tokens.isEmpty || senderId != nil else { return 0 }
        let needles = tokens.map { " " + $0.replacingOccurrences(of: "#", with: "") }
        let hashtags = tokens.filter { $0.hasPrefix("#") }
        let now = Int64(clamping: TrscSearchRetention.nowMs())
        return rows.filter { entry in
            let row = entry.value
            return !row.isExpired(now: now)
                && !isHidden(row)
                && (roomId == nil || row.roomId == roomId)
                && (senderId == nil || row.senderId == senderId)
                && Self.kindMatches(kind, row)
                && needles.allSatisfy { row.normalizedBody.contains($0) }
                && (hashtags.isEmpty || TrscLocalSearchText.satisfiesHashtags(body: row.body, tokens: hashtags))
        }.count
    }

    func recentMedia(joinedRoomIds: Set<String>, limit: Int, offset: Int) -> TrscLocalSearchPage {
        page(kind: .media, joinedRoomIds: joinedRoomIds, limit: limit, offset: offset, matches: { _ in true })
    }

    func recent(kind: TrscLocalSearchKind, joinedRoomIds: Set<String>, limit: Int, offset: Int) -> TrscLocalSearchPage {
        page(kind: kind, joinedRoomIds: joinedRoomIds, limit: limit, offset: offset, matches: { _ in true })
    }

    func roomMatches(roomId: String, query: String, sender: String? = nil, limit: Int) -> TrscLocalRoomMatches {
        let tokens = TrscLocalSearchText.tokenizeChatQuery(query)
        guard !tokens.isEmpty || sender != nil, let eventIds = eventIdsByRoom[roomId], !eventIds.isEmpty else { return .empty }
        var needles: [String] = []
        var hashtags: [String] = []
        needles.reserveCapacity(tokens.count)
        for token in tokens {
            if token.hasPrefix("#") {
                hashtags.append(token)
                needles.append(" " + String(token.dropFirst()))
            } else {
                needles.append(" " + token)
            }
        }
        let now = Int64(clamping: TrscSearchRetention.nowMs())
        var matched: [(id: String, ts: Int64)] = []
        for eventId in eventIds {
            guard let row = rows[eventId], !row.isExpired(now: now), !isHidden(row) else { continue }
            if let sender, row.senderId != sender { continue }
            var isMatch = true
            for needle in needles where !row.normalizedBody.contains(needle) {
                isMatch = false
                break
            }
            if isMatch, !hashtags.isEmpty, !TrscLocalSearchText.satisfiesHashtags(body: row.body, tokens: hashtags) { isMatch = false }
            if isMatch { matched.append((eventId, row.originServerTs)) }
        }
        let sorted = matched.sorted { lhs, rhs in
            lhs.ts == rhs.ts ? lhs.id > rhs.id : lhs.ts > rhs.ts
        }
        var ids: [String] = []
        var stamps: [Int64] = []
        ids.reserveCapacity(min(limit, sorted.count))
        stamps.reserveCapacity(min(limit, sorted.count))
        for item in sorted.prefix(limit) {
            ids.append(item.id)
            stamps.append(item.ts)
        }
        return TrscLocalRoomMatches(eventIds: ids, timestamps: stamps, total: sorted.count)
    }

    func oldestEvent(roomId: String) -> (eventId: String, originServerTs: Int64)? {
        guard let eventIds = eventIdsByRoom[roomId] else { return nil }
        let now = Int64(clamping: TrscSearchRetention.nowMs())
        var oldest: (eventId: String, originServerTs: Int64)?
        for eventId in eventIds {
            guard let row = rows[eventId], !row.isExpired(now: now), !isHidden(row) else { continue }
            if let current = oldest, current.originServerTs <= row.originServerTs { continue }
            oldest = (eventId, row.originServerTs)
        }
        return oldest
    }

    func rowCount(roomId: String) -> Int {
        eventIdsByRoom[roomId]?.count ?? 0
    }

    func cursorEvents(roomId: String) -> (oldest: (eventId: String, originServerTs: Int64)?,
                                           newest: (eventId: String, originServerTs: Int64)?) {
        guard let eventIds = eventIdsByRoom[roomId] else { return (nil, nil) }
        var oldest: (String, Int64)?
        var newest: (String, Int64)?
        for eventId in eventIds {
            guard let row = rows[eventId] else { continue }
            if oldest == nil || row.originServerTs < oldest!.1 { oldest = (eventId, row.originServerTs) }
            if newest == nil || row.originServerTs > newest!.1 { newest = (eventId, row.originServerTs) }
        }
        return (oldest, newest)
    }

    func contains(eventId: String) -> Bool {
        rows[eventId] != nil || redactedEventIds.contains(eventId)
    }

    func rows(forEventIds eventIds: [String]) -> [TrscLocalSearchHit] {
        let now = Int64(clamping: TrscSearchRetention.nowMs())
        return eventIds.compactMap { eventId in
            guard let row = rows[eventId], !row.isExpired(now: now), !isHidden(row) else { return nil }
            return row.hit(eventId: eventId)
        }
    }

    private func page(
        kind: TrscLocalSearchKind,
        joinedRoomIds: Set<String>,
        limit: Int,
        offset: Int,
        roomId: String? = nil,
        senderId: String? = nil,
        matches: (TrscSearchIndexRow) -> Bool,
        postMatch: ((TrscSearchIndexRow) -> Bool)? = nil
    ) -> TrscLocalSearchPage {
        let now = Int64(clamping: TrscSearchRetention.nowMs())
        let sorted = rows
            .filter {
                !$0.value.isExpired(now: now)
                    && !isHidden($0.value)
                    && (roomId == nil || $0.value.roomId == roomId)
                    && (senderId == nil || $0.value.senderId == senderId)
                    && Self.kindMatches(kind, $0.value)
                    && matches($0.value)
            }
            .sorted { $0.value.originServerTs > $1.value.originServerTs }

        var hits: [TrscLocalSearchHit] = []
        hits.reserveCapacity(limit)
        var scanned = 0
        for (eventId, row) in sorted.dropFirst(offset) {
            if scanned == limit { break }
            scanned += 1
            guard joinedRoomIds.contains(row.roomId) else { continue }
            if let postMatch, !postMatch(row) { continue }
            hits.append(row.hit(eventId: eventId))
        }
        return TrscLocalSearchPage(hits: hits, scanned: scanned)
    }

    private static func kindMatches(_ kind: TrscLocalSearchKind, _ row: TrscSearchIndexRow) -> Bool {
        switch kind {
        case .text:
            return !TrscLocalSearchTypes.mediaMsgTypes.contains(row.msgType)
        case .media:
            return TrscLocalSearchTypes.mediaMsgTypes.contains(row.msgType)
        case .files:
            return row.msgType == kMXMessageTypeFile
        case .audio:
            return row.msgType == kMXMessageTypeAudio
        case .audioAndFiles:
            return row.msgType == kMXMessageTypeAudio || row.msgType == kMXMessageTypeFile
        case .links:
            let isText = row.msgType == kMXMessageTypeText
                || row.msgType == kMXMessageTypeNotice
                || row.msgType == kMXMessageTypeEmote
            return isText && TrscSearchLink.first(in: row.body) != nil
        case .any:
            return true
        }
    }
}
