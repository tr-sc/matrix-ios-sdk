//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

@MainActor
public final class TrscSearchHistoryBackfill {
    public static let eventBudget = 3000
    private static let pageSize = 100
    private static let pauseBetweenPagesNs: UInt64 = 150_000_000
    private static let maxEmptyPages = 5
    private static let maxUndecryptableStreak = 50
    private static let decryptChunkSize = 25

    public enum Event {
        case progress(indexed: Int)
        case finished
    }

    private let roomId: String
    private weak var session: MXSession?
    private let onEvent: (Event) -> Void
    private let eventBudget: Int
    private let generation: Int
    private var task: Task<Void, Never>?
    private var operation: MXHTTPOperation?
    private(set) var isRunning = false
    private var undecryptableStreak = 0

    public init(
        roomId: String,
        session: MXSession,
        eventBudget: Int = 3000,
        generation: Int? = nil,
        onEvent: @escaping (Event) -> Void
    ) {
        self.roomId = roomId
        self.session = session
        self.eventBudget = eventBudget
        self.generation = generation ?? session.trscLocalSearchService.currentGeneration
        self.onEvent = onEvent
    }

    public func start() {
        guard task == nil else { return }
        isRunning = true
        task = Task { @MainActor [weak self] in
            await self?.run()
        }
    }

    public func cancel() {
        task?.cancel()
        task = nil
        operation?.cancel()
        operation = nil
        isRunning = false
    }

    private func isCurrent(_ searchIndex: TrscLocalSearchService) -> Bool {
        searchIndex.currentGeneration == generation
    }

    private func run() async {
        defer {
            isRunning = false
            task = nil
            onEvent(.finished)
        }
        guard let session, session.myUserId != nil else { return }
        let searchIndex = session.trscLocalSearchService
        guard isCurrent(searchIndex) else { return }
        let saved = await searchIndex.historyState(roomId: roomId)
        guard isCurrent(searchIndex), !Task.isCancelled else { return }
        if saved.reachedStart || saved.isFull { return }
        var token: String?
        if let resume = saved.token {
            token = resume
        } else {
            switch await startToken(session: session, searchIndex: searchIndex) {
            case .token(let start): token = start
            case .fromEnd: token = nil
            case .failed: return
            }
        }
        guard isCurrent(searchIndex), !Task.isCancelled else { return }
        var fetched = 0
        var failures = 0
        var emptyPages = 0
        undecryptableStreak = 0
        while !Task.isCancelled, fetched < eventBudget {
            guard isCurrent(searchIndex) else { return }
            guard let page = await fetchPage(session: session, from: token) else {
                failures += 1
                if failures >= 2 { return }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            guard isCurrent(searchIndex), !Task.isCancelled else { return }
            failures = 0
            fetched += page.events.count
            let (indexed, keysMissing, limitReached) = await index(
                page.events, session: session, searchIndex: searchIndex
            )
            guard !Task.isCancelled else { return }
            guard isCurrent(searchIndex) else { return }
            MXLog.debug("[TrscSearchHistoryBackfill] room=\(roomId) page=\(page.events.count) indexed=\(indexed) fetched=\(fetched) end=\(page.end != nil) utd=\(undecryptableStreak)")
            if indexed > 0 { onEvent(.progress(indexed: indexed)) }
            if keysMissing || limitReached {
                let retryToken = page.start ?? token
                if limitReached || retryToken != token {
                    await searchIndex.saveHistoryDepth(roomId: roomId, token: retryToken, reachedStart: false)
                }
                return
            }
            guard let next = page.end, next != token else {
                await searchIndex.saveHistoryDepth(roomId: roomId, token: token, reachedStart: true)
                return
            }
            await searchIndex.saveHistoryDepth(roomId: roomId, token: next, reachedStart: false)
            if page.events.isEmpty {
                emptyPages += 1
                if emptyPages >= Self.maxEmptyPages { return }
            } else {
                emptyPages = 0
            }
            token = next
            if await searchIndex.historyState(roomId: roomId).isFull { return }
            try? await Task.sleep(nanoseconds: Self.pauseBetweenPagesNs)
        }
    }

    private struct Page {
        let events: [MXEvent]
        let start: String?
        let end: String?
    }

    private enum StartToken {
        case token(String)
        case fromEnd
        case failed
    }

    private func startToken(session: MXSession, searchIndex: TrscLocalSearchService) async -> StartToken {
        guard let oldest = await searchIndex.oldestEvent(roomId: roomId) else { return .fromEnd }
        let roomId = roomId
        return await withCheckedContinuation { (continuation: CheckedContinuation<StartToken, Never>) in
            session.matrixRestClient.context(ofEvent: oldest.eventId, inRoom: roomId, limit: 0, filter: nil) { response in
                if case .success(let context) = response, let start = context.start, !start.isEmpty {
                    continuation.resume(returning: .token(start))
                } else {
                    continuation.resume(returning: .failed)
                }
            }
        }
    }

    private func fetchPage(session: MXSession, from token: String?) async -> Page? {
        let filter = MXRoomEventFilter()
        filter.types = [
            kMXEventTypeStringRoomMessage,
            kMXEventTypeStringRoomEncrypted,
            kMXEventTypeStringRoomRedaction,
        ]
        let roomId = roomId
        return await withCheckedContinuation { (continuation: CheckedContinuation<Page?, Never>) in
            operation = session.matrixRestClient.__messages(
                forRoom: roomId,
                from: token,
                direction: .backwards,
                limit: Self.pageSize,
                filter: filter,
                success: { response in
                    continuation.resume(returning: Page(
                        events: response?.chunk ?? [],
                        start: response?.start,
                        end: response?.end
                    ))
                },
                failure: { _ in
                    continuation.resume(returning: nil)
                }
            )
        }
    }

    private func index(
        _ events: [MXEvent],
        session: MXSession,
        searchIndex: TrscLocalSearchService
    ) async -> (indexed: Int, keysMissing: Bool, limitReached: Bool) {
        var indexed = 0
        var start = 0
        var sawUndecryptable = false
        var limitReached = false
        while start < events.count, !limitReached {
            if Task.isCancelled || !isCurrent(searchIndex) { break }
            let end = min(start + Self.decryptChunkSize, events.count)
            let chunk = Array(events[start ..< end])
            start = end
            let encrypted = chunk.filter { $0.eventType == .roomEncrypted && $0.clear == nil }
            if !encrypted.isEmpty {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    session.decryptEvents(encrypted, inTimeline: nil) { _ in continuation.resume() }
                }
                guard isCurrent(searchIndex) else { break }
            }
            for event in chunk {
                if Task.isCancelled || !isCurrent(searchIndex) { break }
                if event.eventType == .roomEncrypted, event.clear == nil {
                    undecryptableStreak += 1
                    sawUndecryptable = true
                    continue
                }
                undecryptableStreak = 0
                let clear = event.clear ?? event
                if clear.eventType == .roomRedaction {
                    if let targetId = TrscIndexableEvent.redactionTarget(from: event), !targetId.isEmpty {
                        await searchIndex.remove(eventId: targetId, roomId: roomId)
                    }
                    continue
                }
                guard let indexable = TrscIndexableEvent(event: event) else { continue }
                if let targetId = indexable.replacesEventId,
                   let original = session.store?.event(withEventId: targetId, inRoom: indexable.roomId) {
                    guard !original.isRedactedEvent(), original.sender == indexable.senderId else { continue }
                }
                let attempt = await searchIndex.indexHistoryAttempt(indexable, ownerUserId: session.myUserId)
                if attempt.indexed { indexed += 1 }
                if attempt.limitReached {
                    limitReached = true
                    break
                }
            }
            if undecryptableStreak >= Self.maxUndecryptableStreak {
                return (indexed, true, limitReached)
            }
        }
        return (indexed, sawUndecryptable, limitReached)
    }
}
