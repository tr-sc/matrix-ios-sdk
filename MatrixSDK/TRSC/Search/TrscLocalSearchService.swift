//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import Foundation
import ObjectiveC

@MainActor
public final class TrscLocalSearchService: NSObject {

    static let perRoomLimit = 2000
    static let minRoomLimit = 200
    static let totalRowBudget = 50_000
    static let maxUndecryptableStreak = 50
    private static let batchSize = 100

    public private(set) var status = TrscLocalIndexStatus()

    private enum BufferedLiveAction {
        case event(MXEvent)
        case decrypted(roomId: String, eventId: String)
    }

    var currentGeneration: Int { generation }

    private weak var session: MXSession?
    private let engine: TrscLocalSearchEngine
    private let persistence: TrscLocalSearchPersistence?
    private let activityGate: TrscLocalSearchActivityGate

    private var statusObservers: [UUID: @MainActor (TrscLocalIndexStatus) -> Void] = [:]
    private var runTask: Task<Void, Never>?
    private var setupTask: Task<Void, Never>?
    private var setupDone = false
    private var setupSequence = 0
    private var startedForUserId: String?
    private var generation = 0
    private var indexedRoomIds: Set<String> = []
    private var roomTasks: [String: Task<Int, Never>] = [:]
    private var backfills: [UUID: TrscSearchHistoryBackfill] = [:]
    private var pendingEditTargets: Set<String> = []
    private var liveListener: Any?
    private var decryptObserver: NSObjectProtocol?
    private var bufferingLiveActions = false
    private var bufferedLiveActions: [BufferedLiveAction] = []
    private var hiddenBefore: [String: Int64] = [:]
    private var pendingUTD: [String: Set<String>] = [:]

    init(session: MXSession, activityGate: TrscLocalSearchActivityGate) {
        self.session = session
        self.activityGate = activityGate
        let store = session.store as? MXSQLiteStore
        let persistence = store.map { store in
            TrscLocalSearchPersistence(databaseProvider: { [weak store] in store?.database })
        }
        self.persistence = persistence
        self.engine = TrscLocalSearchEngine(persistence: persistence)
        super.init()
    }

    convenience init(session: MXSession) {
        self.init(session: session, activityGate: TrscLocalSearchActivityGate())
    }

    convenience init(session: MXSession, initiallyActive: Bool) {
        self.init(session: session, activityGate: TrscLocalSearchActivityGate(initiallyActive: initiallyActive))
    }

    public func startIndexing() {
        guard runTask == nil else { return }
        let startGeneration = generation
        runTask = Task { [weak self] in
            guard let self else { return }
            guard !Task.isCancelled, self.generation == startGeneration else { return }
            await self.ensureSetup()
            guard !Task.isCancelled, self.generation == startGeneration else { return }
            await self.run(generation: startGeneration)
            if self.generation == startGeneration { self.runTask = nil }
        }
    }

    public func indexRoom(_ roomId: String) async {
        await prioritize(roomId: roomId)
    }

    public func deepenRoom(
        roomId: String,
        eventBudget: Int = 3000
    ) -> AsyncStream<TrscRoomDeepening> {
        AsyncStream { continuation in
            guard let session = self.session else {
                continuation.finish()
                return
            }
            let id = UUID()
            let backfill = TrscSearchHistoryBackfill(
                roomId: roomId, session: session, eventBudget: eventBudget, generation: self.generation
            ) { [weak self] event in
                switch event {
                case .progress(let indexed):
                    continuation.yield(TrscRoomDeepening(indexedEvents: indexed, isFinished: false))
                case .finished:
                    self?.backfills.removeValue(forKey: id)
                    continuation.yield(TrscRoomDeepening(indexedEvents: 0, isFinished: true))
                    continuation.finish()
                }
            }
            self.backfills[id] = backfill
            continuation.onTermination = { @Sendable _ in
                Task { @MainActor [weak self] in
                    self?.backfills.removeValue(forKey: id)
                    backfill.cancel()
                }
            }
            backfill.start()
        }
    }

    public func prioritize(roomId: String) async {
        let startGeneration = generation
        await ensureSetup()
        guard generation == startGeneration else { return }
        guard let session = session, let store = session.store, let userId = session.myUserId else { return }
        guard !indexedRoomIds.contains(roomId) else { return }
        await engine.prepare(ownerUserId: userId)
        let roomLimit = Self.roomLimit(for: (session.rooms ?? []).filter { $0.summary?.membership == .join }.count)
        await engine.setRowLimits(room: roomLimit, total: Self.totalRowBudget)
        _ = await indexRoomOnce(roomId: roomId, store: store, session: session, budget: roomLimit,
                                generation: startGeneration)
    }

    public func addStatusObserver(_ observer: @escaping @MainActor (TrscLocalIndexStatus) -> Void) -> UUID {
        let id = UUID()
        statusObservers[id] = observer
        observer(status)
        return id
    }

    public func removeStatusObserver(_ id: UUID?) {
        guard let id else { return }
        statusObservers[id] = nil
    }

    public func indexStatus() -> AsyncStream<TrscLocalIndexStatus> {
        AsyncStream { continuation in
            let id = addStatusObserver { status in
                continuation.yield(status)
            }
            continuation.onTermination = { @Sendable _ in
                Task { @MainActor [weak self] in self?.removeStatusObserver(id) }
            }
        }
    }

    public func stopAndClear() {
        runTask?.cancel()
        runTask = nil
        setupTask?.cancel()
        setupTask = nil
        setupDone = false
        setupSequence += 1
        for task in roomTasks.values { task.cancel() }
        roomTasks = [:]
        let activeBackfills = Array(backfills.values)
        backfills.removeAll()
        for backfill in activeBackfills { backfill.cancel() }
        indexedRoomIds = []
        pendingEditTargets = []
        pendingUTD.removeAll()
        generation += 1
        startedForUserId = nil
        stopLiveIndexing()
        bufferingLiveActions = false
        bufferedLiveActions.removeAll()
        generation += 1
        Task { await self.engine.clear() }
        status = TrscLocalIndexStatus()
        for observer in statusObservers.values { observer(status) }
    }

    private func ensureSetup() async {
        if setupDone { return }
        if let setupTask {
            await setupTask.value
            return
        }
        let startGeneration = generation
        let sequence = setupSequence
        let task = Task { @MainActor [weak self] in
            guard let self, self.generation == startGeneration, self.setupSequence == sequence,
                  let session = self.session, let userId = session.myUserId else { return }
            self.startedForUserId = userId
            self.bufferingLiveActions = true
            self.bufferedLiveActions.removeAll()
            self.attachLive(session: session)
            if let persistence = self.persistence {
                let snapshot = await Task.detached(priority: .utility) {
                    persistence.load(formatVersion: TrscLocalSearchTypes.formatVersion, ownerUserId: userId)
                }.value
                guard self.generation == startGeneration, self.setupSequence == sequence else { return }
                self.pendingUTD = snapshot.pending
                await self.engine.restore(
                    ownerUserId: userId,
                    rows: snapshot.rows,
                    tombstones: snapshot.tombstones,
                    historyDepth: snapshot.historyDepth,
                    historyTouched: snapshot.historyTouched
                )
                guard self.generation == startGeneration, self.setupSequence == sequence else {
                    await self.engine.clear(ifOwnedBy: userId)
                    return
                }
            } else {
                await self.engine.prepare(ownerUserId: userId)
                guard self.generation == startGeneration, self.setupSequence == sequence else { return }
            }
            await self.engine.setHiddenBefore(self.hiddenBefore)
            let joinedCount = (session.rooms ?? []).filter { $0.summary?.membership == .join }.count
            await self.engine.setRowLimits(room: Self.roomLimit(for: joinedCount), total: Self.totalRowBudget)
            _ = await self.engine.purgeExpired(now: Int64(clamping: TrscSearchRetention.nowMs()))
            let count = await self.engine.count
            guard self.generation == startGeneration, self.setupSequence == sequence else { return }
            self.publish { $0.indexedEvents = count }
            self.setupDone = true
            self.flushBufferedLiveActions()
        }
        setupTask = task
        await task.value
        if setupSequence == sequence { setupTask = nil }
    }

    private func attachLive(session: MXSession) {
        stopLiveIndexing()
        liveListener = session.listenToEvents([.roomMessage, .roomEncrypted, .roomRedaction]) { [weak self] event, direction, _ in
            guard direction == .forwards else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.bufferingLiveActions {
                    self.bufferedLiveActions.append(.event(event))
                } else {
                    self.indexLive(event: event)
                }
            }
        }
        decryptObserver = NotificationCenter.default.addObserver(
            forName: .mxEventDidDecrypt,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let event = note.object as? MXEvent,
                  let roomId = event.roomId, let eventId = event.eventId else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.bufferingLiveActions {
                    self.bufferedLiveActions.append(.decrypted(roomId: roomId, eventId: eventId))
                } else {
                    self.indexAfterDecryption(roomId: roomId, eventId: eventId)
                }
            }
        }
    }

    private func flushBufferedLiveActions() {
        bufferingLiveActions = false
        let actions = bufferedLiveActions
        bufferedLiveActions.removeAll()
        for action in actions {
            switch action {
            case .event(let event):
                indexLive(event: event)
            case .decrypted(let roomId, let eventId):
                indexAfterDecryption(roomId: roomId, eventId: eventId)
            }
        }
    }

    private func stopLiveIndexing() {
        pendingEditTargets.removeAll()
        if let liveListener { session?.removeListener(liveListener) }
        liveListener = nil
        if let decryptObserver { NotificationCenter.default.removeObserver(decryptObserver) }
        decryptObserver = nil
    }

    private func publish(_ mutate: (inout TrscLocalIndexStatus) -> Void) {
        mutate(&status)
        for observer in statusObservers.values { observer(status) }
    }

    private func run(generation startGeneration: Int) async {
        guard let session = session, let store = session.store, let userId = session.myUserId else { return }
        guard generation == startGeneration else { return }
        await engine.prepare(ownerUserId: userId)
        await engine.setHiddenBefore(hiddenBefore)
        guard generation == startGeneration else { return }

        let joinedRooms = session.rooms.filter { $0.summary?.membership == .join }
        let joinedIds = Set(joinedRooms.compactMap(\.roomId))
        let roomLimit = Self.roomLimit(for: joinedRooms.count)
        await engine.setRowLimits(room: roomLimit, total: Self.totalRowBudget)
        await engine.purgeRoomsOutside(joinedIds)
        guard generation == startGeneration else { return }
        await retryPendingUTD(
            session: session, store: store, joinedRoomIds: joinedIds, owner: userId,
            generation: startGeneration
        )
        guard generation == startGeneration else { return }

        let indexedBeforeRun = status.indexedEvents
        publish { $0 = TrscLocalIndexStatus(indexedEvents: indexedBeforeRun, roomsPending: joinedRooms.count, isRunning: true) }

        for room in joinedRooms {
            guard generation == startGeneration else { return }
            guard await activityGate.waitUntilActive() else { return }
            guard let roomId = room.roomId else { continue }
            if indexedRoomIds.contains(roomId) {
                publish { $0.roomsPending -= 1 }
                continue
            }
            _ = await indexRoomOnce(roomId: roomId, store: store, session: session, budget: roomLimit,
                                    generation: startGeneration)
            guard generation == startGeneration else { return }
            let total = await engine.count
            publish { $0.indexedEvents = total; $0.roomsPending -= 1 }
            await Task.yield()
        }
        guard generation == startGeneration else { return }
        let indexedAfterRun = status.indexedEvents
        publish { $0.isRunning = false; $0.roomsPending = 0; $0.indexedEvents = indexedAfterRun }
    }

    private static func roomLimit(for roomCount: Int) -> Int {
        guard roomCount > 0 else { return perRoomLimit }
        return max(minRoomLimit, min(perRoomLimit, totalRowBudget / roomCount))
    }

    private func indexRoomOnce(
        roomId: String,
        store: MXStore,
        session: MXSession,
        budget: Int,
        generation startGeneration: Int
    ) async -> Int {
        if let running = roomTasks[roomId] {
            return await running.value
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return 0 }
            let added = await self.indexRoom(roomId: roomId, store: store, session: session, budget: budget,
                                             generation: startGeneration)
            guard self.generation == startGeneration else { return added }
            self.indexedRoomIds.insert(roomId)
            return added
        }
        roomTasks[roomId] = task
        let value = await task.value
        roomTasks[roomId] = nil
        return value
    }

    private func indexRoom(
        roomId: String,
        store: MXStore,
        session: MXSession,
        budget: Int,
        generation startGeneration: Int
    ) async -> Int {
        guard let userId = session.myUserId, generation == startGeneration else { return 0 }
        if let timelineStore = store as? MXTimelineStore {
            return await indexRoomWithTimelineStore(
                roomId: roomId, store: store, timelineStore: timelineStore, session: session,
                owner: userId, budget: budget, generation: startGeneration
            )
        }
        return await indexRoomFromEnumerator(
            roomId: roomId, store: store, session: session, owner: userId,
            budget: budget, generation: startGeneration
        )
    }

    private static let indexedEventTypes: Set<String> = [
        kMXEventTypeStringRoomMessage,
        kMXEventTypeStringRoomEncrypted,
        kMXEventTypeStringRoomRedaction,
    ]

    private func indexRoomWithTimelineStore(
        roomId: String,
        store: MXStore,
        timelineStore: MXTimelineStore,
        session: MXSession,
        owner: String,
        budget: Int,
        generation startGeneration: Int
    ) async -> Int {
        guard budget > 0 else { return 0 }
        var indexed = 0
        var streak = 0
        var deferred: [String: TrscIndexableEvent] = [:]
        var cursor = await engine.regularCursorEvents(roomId: roomId)

        if cursor.newest == nil {
            guard await activityGate.waitUntilActive() else { return 0 }
            let page = timelineStore.latestPage(
                inRoom: roomId, thread: nil, limit: UInt(budget), types: Self.indexedEventTypes
            )
            if !page.events.isEmpty {
                _ = await ingest(
                    page.events, roomId: roomId, store: store, session: session, owner: owner,
                    generation: startGeneration, maxAdded: budget, added: &indexed,
                    undecryptableStreak: &streak, deferredEdits: &deferred
                )
            }
            cursor = await engine.regularCursorEvents(roomId: roomId)
        } else if let newest = cursor.newest,
                  let newestOrder = order(of: newest.eventId, roomId: roomId, timelineStore: timelineStore) {
            var after = newestOrder
            while true {
                guard generation == startGeneration, await activityGate.waitUntilActive() else { break }
                let page = timelineStore.page(
                    inRoom: roomId, thread: nil, afterOrder: after,
                    limit: UInt(Self.batchSize), types: Self.indexedEventTypes
                )
                if page.events.isEmpty { break }
                let result = await ingest(
                    page.events, roomId: roomId, store: store, session: session, owner: owner,
                    generation: startGeneration, maxAdded: Int.max, added: &indexed,
                    undecryptableStreak: &streak, deferredEdits: &deferred
                )
                if result == .stopped || result == .capacityReached { return indexed }
                guard let lastEvent = page.events.last,
                      let lastOrder = order(of: lastEvent.eventId, roomId: roomId, timelineStore: timelineStore),
                      lastOrder > after else { break }
                after = lastOrder
                if page.reachedLiveEdge { break }
            }
        }

        var count = await engine.regularRowCount(roomId: roomId)
        if count < budget, let oldest = cursor.oldest,
           let oldestOrder = order(of: oldest.eventId, roomId: roomId, timelineStore: timelineStore) {
            var before = oldestOrder
            let hiddenMark = hiddenBefore[roomId]
            while count < budget {
                guard generation == startGeneration, await activityGate.waitUntilActive() else { break }
                let page = timelineStore.page(
                    inRoom: roomId, thread: nil, beforeOrder: before,
                    limit: UInt(min(Self.batchSize, budget - count)), types: Self.indexedEventTypes
                )
                if page.events.isEmpty { break }
                if let mark = hiddenMark, let first = page.events.first, first.originServerTs <= mark {
                    let visible = page.events.filter { $0.originServerTs > mark }
                    if !visible.isEmpty {
                        _ = await ingest(
                            visible, roomId: roomId, store: store, session: session, owner: owner,
                            generation: startGeneration, maxAdded: max(0, budget - count),
                            added: &indexed, undecryptableStreak: &streak, deferredEdits: &deferred
                        )
                    }
                    break
                }
                let result = await ingest(
                    page.events, roomId: roomId, store: store, session: session, owner: owner,
                    generation: startGeneration, maxAdded: max(0, budget - count),
                    added: &indexed, undecryptableStreak: &streak, deferredEdits: &deferred
                )
                if result == .stopped || result == .capacityReached { break }
                count = await engine.regularRowCount(roomId: roomId)
                guard let firstEvent = page.events.first,
                      let firstOrder = order(of: firstEvent.eventId, roomId: roomId, timelineStore: timelineStore),
                      firstOrder < before else { break }
                before = firstOrder
                if page.reachedRoomStart { break }
            }
        }
        return indexed
    }

    private func indexRoomFromEnumerator(
        roomId: String,
        store: MXStore,
        session: MXSession,
        owner: String,
        budget: Int,
        generation startGeneration: Int
    ) async -> Int {
        let enumerator = store.messagesEnumerator(forRoom: roomId)
        let initial = await engine.regularRowCount(roomId: roomId) == 0
        var indexed = 0
        var streak = 0
        var deferred: [String: TrscIndexableEvent] = [:]
        var scanned = 0
        let scanCap = Self.perRoomLimit * 10

        while true {
            if initial ? indexed >= budget : scanned >= scanCap { break }
            guard generation == startGeneration, await activityGate.waitUntilActive() else { break }
            guard let batch = enumerator.nextEventsBatch(UInt(Self.batchSize), threadId: nil), !batch.isEmpty else { break }
            let events: [MXEvent]
            var firstKnown: Int?
            if initial {
                events = batch
            } else {
                for (index, event) in batch.enumerated() {
                    guard let eventId = event.eventId else { continue }
                    if await engine.contains(eventId: eventId, roomId: roomId) {
                        firstKnown = index
                        break
                    }
                }
                events = Array(batch.prefix(firstKnown ?? batch.count))
            }
            if !events.isEmpty {
                let result = await ingest(
                    events, roomId: roomId, store: store, session: session, owner: owner,
                    generation: startGeneration, maxAdded: initial ? budget - indexed : Int.max,
                    added: &indexed, undecryptableStreak: &streak, deferredEdits: &deferred
                )
                if result == .stopped || result == .capacityReached { break }
            }
            scanned += batch.count
            if firstKnown != nil { break }
            await Task.yield()
        }
        return indexed
    }

    private enum IngestResult {
        case completed
        case budgetReached
        case capacityReached
        case stopped
    }

    private func ingest(
        _ batch: [MXEvent],
        roomId: String,
        store: MXStore,
        session: MXSession,
        owner: String,
        generation startGeneration: Int,
        maxAdded: Int,
        added: inout Int,
        undecryptableStreak: inout Int,
        deferredEdits: inout [String: TrscIndexableEvent]
    ) async -> IngestResult {
        guard generation == startGeneration else { return .stopped }
        guard await activityGate.waitUntilActive() else { return .stopped }
        guard maxAdded > 0 else { return .budgetReached }
        let addedBefore = added
        let encrypted = batch.filter { $0.eventType == .roomEncrypted && $0.clear == nil }
        let awaitingKey = Set(encrypted.compactMap(\.eventId))
        if !encrypted.isEmpty {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                session.decryptEvents(encrypted, inTimeline: nil) { _ in continuation.resume() }
            }
            guard generation == startGeneration else { return .stopped }
        }
        for event in batch {
            guard generation == startGeneration else { return .stopped }
            if let mark = hiddenBefore[roomId], event.originServerTs <= mark {
                if let eventId = event.eventId { clearPending(eventId: eventId, roomId: roomId) }
                continue
            }
            let now = Int64(clamping: TrscSearchRetention.nowMs())
            if let deadline = TrscSearchRetention.localDeadlineMs(of: event),
               Int64(clamping: deadline) <= now {
                if let eventId = event.eventId { clearPending(eventId: eventId, roomId: roomId) }
                continue
            }
            if event.eventType == .roomEncrypted, event.clear == nil {
                if let eventId = event.eventId {
                    recordPending(eventId: eventId, roomId: roomId, ts: Int64(clamping: event.originServerTs))
                }
                undecryptableStreak += 1
                if undecryptableStreak >= Self.maxUndecryptableStreak { return .stopped }
                continue
            }
            undecryptableStreak = 0
            let clear = event.clear ?? event
            if clear.eventType == .roomRedaction {
                if let redacted = event.redacts ?? clear.redacts {
                    clearPending(eventId: redacted, roomId: roomId)
                    await engine.remove(eventId: redacted, roomId: roomId, ownerUserId: owner)
                }
                if let eventId = event.eventId { clearPending(eventId: eventId, roomId: roomId) }
                continue
            }
            if event.isRedactedEvent() {
                if let eventId = event.eventId {
                    clearPending(eventId: eventId, roomId: roomId)
                    await engine.remove(eventId: eventId, roomId: roomId, ownerUserId: owner)
                }
                continue
            }
            guard let indexable = TrscIndexableEvent(event: event) else {
                if let eventId = event.eventId { clearPending(eventId: eventId, roomId: roomId) }
                continue
            }
            if awaitingKey.contains(indexable.eventId) {
                guard let current = store.event(withEventId: indexable.eventId, inRoom: roomId),
                      !current.isRedactedEvent() else {
                    clearPending(eventId: indexable.eventId, roomId: roomId)
                    continue
                }
            }
            let currentResult = await indexCurrent(
                indexable,
                store: store,
                owner: owner,
                decryptedBatch: encrypted,
                deferredEdit: deferredEdits.removeValue(forKey: indexable.eventId)
            )
            guard generation == startGeneration else { return .stopped }
            if currentResult.limitReached { return .capacityReached }
            let wasAdded = currentResult.added
            if !wasAdded, let target = indexable.replacesEventId, pendingEditTargets.contains(target),
               indexable.originServerTs > (deferredEdits[target]?.originServerTs ?? .min) {
                deferredEdits[target] = indexable
            }
            if wasAdded { added += 1 }
            clearPending(eventId: indexable.eventId, roomId: roomId)
            if added - addedBefore >= maxAdded { return .budgetReached }
        }
        await Task.yield()
        return .completed
    }

    private func order(of eventId: String, roomId: String, timelineStore: MXTimelineStore) -> Int64? {
        var order: Int64 = 0
        if timelineStore.order(ofEvent: eventId, inRoom: roomId, order: &order) {
            return order
        }
        if let event = timelineStore.event(withEventId: eventId, inRoom: roomId), event.hasTrscOrder {
            return event.trscOrder
        }
        return nil
    }

    private func indexCurrent(
        _ event: TrscIndexableEvent,
        store: MXStore,
        owner: String,
        decryptedBatch: [MXEvent] = [],
        deferredEdit: TrscIndexableEvent? = nil
    ) async -> (added: Bool, limitReached: Bool) {
        let now = Int64(clamping: TrscSearchRetention.nowMs())
        if let expires = event.expiresAtMs, expires <= now { return (false, false) }
        if let mark = hiddenBefore[event.roomId], event.originServerTs <= mark { return (false, false) }
        guard canIndexEdit(event, store: store, decryptedBatch: decryptedBatch) else { return (false, false) }
        let startGeneration = generation
        let result = await engine.indexResult(event, ownerUserId: owner)
        guard generation == startGeneration else { return (false, result.limitReached) }
        if result.limitReached { return (false, true) }
        let added = result.indexed
        guard pendingEditTargets.remove(event.eventId) != nil else { return (added, false) }
        let edits = store.relations(forEvent: event.eventId, inRoom: event.roomId, relationType: MXEventRelationTypeReplace)
        var candidates = edits.compactMap { TrscIndexableEvent(event: $0) }
        if let deferredEdit,
           let current = store.event(withEventId: deferredEdit.eventId, inRoom: event.roomId),
           current.sender == event.senderId, !current.isRedactedEvent() {
            candidates.append(deferredEdit)
        }
        let latest = candidates.filter { $0.replacesEventId == event.eventId && $0.senderId == event.senderId }
            .max { $0.originServerTs < $1.originServerTs }
        if let latest, event.replacesEventId == nil, visibleOriginal(of: latest, store: store) != nil {
            _ = await engine.index(latest, ownerUserId: owner)
        }
        return (added, false)
    }

    private func visibleOriginal(of event: TrscIndexableEvent, store: MXStore) -> MXEvent? {
        guard let originalId = event.replacesEventId,
              let original = store.event(withEventId: originalId, inRoom: event.roomId),
              original.sender == event.senderId, original.roomId == event.roomId,
              !original.isRedactedEvent() else { return nil }
        return original
    }

    private func canIndexEdit(_ event: TrscIndexableEvent, store: MXStore, decryptedBatch: [MXEvent]) -> Bool {
        guard let originalId = event.replacesEventId else { return true }
        guard let original = visibleOriginal(of: event, store: store) else { return true }
        let source: MXEvent
        if original.isEncrypted, original.clear == nil {
            guard let copy = decryptedBatch.first(where: {
                $0.eventId == originalId && $0.roomId == original.roomId && $0.sender == original.sender && $0.clear != nil
            }) else {
                pendingEditTargets.insert(originalId)
                return false
            }
            source = copy
        } else {
            source = original
        }
        guard let target = TrscIndexableEvent(event: source) else { return false }
        return target.replacesEventId == nil
    }

    func indexLive(event: MXEvent) {
        guard let owner = startedForUserId, let roomId = event.roomId else { return }
        let startGeneration = generation
        let clear = event.clear ?? event
        if clear.eventType == .roomRedaction {
            if let redacted = TrscIndexableEvent.redactionTarget(from: event) {
                pendingEditTargets.remove(redacted)
                clearPending(eventId: redacted, roomId: roomId)
                Task { [weak self] in
                    guard let self, self.generation == startGeneration else { return }
                    await self.engine.remove(eventId: redacted, roomId: roomId, ownerUserId: owner)
                }
            }
            return
        }
        if let mark = hiddenBefore[roomId], event.originServerTs <= mark {
            if let eventId = event.eventId { clearPending(eventId: eventId, roomId: roomId) }
            return
        }
        let now = Int64(clamping: TrscSearchRetention.nowMs())
        if let deadline = TrscSearchRetention.localDeadlineMs(of: event),
           Int64(clamping: deadline) <= now {
            if let eventId = event.eventId { clearPending(eventId: eventId, roomId: roomId) }
            return
        }
        if event.eventType == .roomEncrypted, event.clear == nil {
            if let eventId = event.eventId {
                recordPending(eventId: eventId, roomId: roomId, ts: Int64(clamping: event.originServerTs))
            }
            return
        }
        guard let indexable = TrscIndexableEvent(event: event) else { return }
        Task { [weak self] in
            guard let self, self.generation == startGeneration, let store = self.session?.store else { return }
            _ = await self.indexCurrent(indexable, store: store, owner: owner)
            self.clearPending(eventId: indexable.eventId, roomId: roomId)
        }
    }

    private func indexAfterDecryption(roomId: String, eventId: String) {
        let startGeneration = generation
        Task { [weak self] in
            guard let self, self.generation == startGeneration,
                  let owner = self.startedForUserId, let session = self.session,
                  session.myUserId == owner, let store = session.store,
                  let stored = store.event(withEventId: eventId, inRoom: roomId) else { return }
            let clear = stored.clear ?? stored
            if clear.eventType == .roomRedaction {
                if let target = TrscIndexableEvent.redactionTarget(from: stored) {
                    self.pendingEditTargets.remove(target)
                    self.clearPending(eventId: target, roomId: roomId)
                    await self.engine.remove(eventId: target, roomId: roomId, ownerUserId: owner)
                }
                self.clearPending(eventId: eventId, roomId: roomId)
                return
            }
            guard stored.clear != nil, let indexable = TrscIndexableEvent(event: stored) else { return }
            _ = await self.indexCurrent(indexable, store: store, owner: owner)
            self.clearPending(eventId: eventId, roomId: roomId)
        }
    }

    private func recordPending(eventId: String, roomId: String, ts: Int64) {
        if pendingUTD[roomId, default: []].insert(eventId).inserted {
            persistence?.addPending(eventId: eventId, roomId: roomId, ts: ts)
        }
    }

    private func clearPending(eventId: String, roomId: String) {
        guard var ids = pendingUTD[roomId], ids.remove(eventId) != nil else { return }
        if ids.isEmpty { pendingUTD.removeValue(forKey: roomId) } else { pendingUTD[roomId] = ids }
        persistence?.removePending(eventId: eventId, roomId: roomId)
    }

    private func retryPendingUTD(
        session: MXSession,
        store: MXStore,
        joinedRoomIds: Set<String>,
        owner: String,
        generation startGeneration: Int
    ) async {
        guard !pendingUTD.isEmpty else { return }
        for roomId in Array(pendingUTD.keys) where joinedRoomIds.contains(roomId) {
            guard let ids = pendingUTD[roomId], !ids.isEmpty else { continue }
            var events: [MXEvent] = []
            for eventId in ids {
                if let event = store.event(withEventId: eventId, inRoom: roomId) {
                    events.append(event)
                } else {
                    clearPending(eventId: eventId, roomId: roomId)
                }
            }
            guard !events.isEmpty else { continue }
            events.sort { $0.originServerTs < $1.originServerTs }
            var added = 0
            var streak = 0
            var deferred: [String: TrscIndexableEvent] = [:]
            _ = await ingest(
                events, roomId: roomId, store: store, session: session, owner: owner,
                generation: startGeneration, maxAdded: Int.max, added: &added,
                undecryptableStreak: &streak, deferredEdits: &deferred
            )
            guard generation == startGeneration else { return }
        }
    }

    private func joinedRoomIds() -> Set<String> {
        Set((session?.rooms ?? []).filter { $0.summary?.membership == .join }.compactMap(\.roomId))
    }

    public func search(
        query: String,
        kind: TrscLocalSearchKind = .text,
        joinedRoomIds: Set<String>? = nil,
        limit: Int = 30,
        offset: Int = 0,
        roomId: String? = nil,
        senderId: String? = nil,
        matchHashtags: Bool = false
    ) async -> TrscLocalSearchPage {
        await ensureSetup()
        let joined = joinedRoomIds ?? self.joinedRoomIds()
        if let persistence, !matchHashtags {
            let hidden = hiddenBefore
            let now = Int64(clamping: TrscSearchRetention.nowMs())
            let page = await Task.detached(priority: .userInitiated) {
                persistence.search(
                    query: query, kind: kind, joinedRoomIds: joined, limit: limit, offset: offset,
                    roomId: roomId, senderId: senderId, hiddenBefore: hidden, now: now
                )
            }.value
            if let page { return page }
        }
        await engine.setHiddenBefore(hiddenBefore)
        return await engine.search(
            query: query, kind: kind, joinedRoomIds: joined, limit: limit, offset: offset,
            roomId: roomId, senderId: senderId, matchHashtags: matchHashtags
        )
    }

    public func count(
        query: String,
        kind: TrscLocalSearchKind = .text,
        roomId: String? = nil,
        senderId: String? = nil,
        matchHashtags: Bool = false
    ) async -> Int {
        await ensureSetup()
        if let persistence, !matchHashtags {
            let hidden = hiddenBefore
            let now = Int64(clamping: TrscSearchRetention.nowMs())
            let count = await Task.detached(priority: .userInitiated) {
                persistence.count(
                    query: query, kind: kind, roomId: roomId, senderId: senderId,
                    hiddenBefore: hidden, now: now
                )
            }.value
            if let count { return count }
        }
        await engine.setHiddenBefore(hiddenBefore)
        return await engine.count(
            query: query, kind: kind, roomId: roomId, senderId: senderId, matchHashtags: matchHashtags
        )
    }

    public func recent(kind: TrscLocalSearchKind, joinedRoomIds: Set<String>? = nil, limit: Int = 30, offset: Int = 0) async -> TrscLocalSearchPage {
        await ensureSetup()
        let joined = joinedRoomIds ?? self.joinedRoomIds()
        if let persistence {
            let hidden = hiddenBefore
            let now = Int64(clamping: TrscSearchRetention.nowMs())
            let page = await Task.detached(priority: .userInitiated) {
                persistence.recent(kind: kind, joinedRoomIds: joined, limit: limit, offset: offset, hiddenBefore: hidden, now: now)
            }.value
            if let page { return page }
        }
        await engine.setHiddenBefore(hiddenBefore)
        return await engine.recent(kind: kind, joinedRoomIds: joined, limit: limit, offset: offset)
    }

    public func recentMedia(joinedRoomIds: Set<String>? = nil, limit: Int = 30, offset: Int = 0) async -> TrscLocalSearchPage {
        await ensureSetup()
        let joined = joinedRoomIds ?? self.joinedRoomIds()
        if let persistence {
            let hidden = hiddenBefore
            let now = Int64(clamping: TrscSearchRetention.nowMs())
            let page = await Task.detached(priority: .userInitiated) {
                persistence.recent(kind: .media, joinedRoomIds: joined, limit: limit, offset: offset, hiddenBefore: hidden, now: now)
            }.value
            if let page { return page }
        }
        await engine.setHiddenBefore(hiddenBefore)
        return await engine.recentMedia(joinedRoomIds: joined, limit: limit, offset: offset)
    }

    public func roomMatches(roomId: String, query: String, sender: String? = nil, limit: Int = 30) async -> TrscLocalRoomMatches {
        await ensureSetup()
        if let persistence {
            let hidden = hiddenBefore
            let now = Int64(clamping: TrscSearchRetention.nowMs())
            let matches = await Task.detached(priority: .userInitiated) {
                persistence.roomMatches(roomId: roomId, query: query, sender: sender, limit: limit,
                                        hiddenBefore: hidden, now: now)
            }.value
            if let matches { return matches }
        }
        await engine.setHiddenBefore(hiddenBefore)
        return await engine.roomMatches(roomId: roomId, query: query, sender: sender, limit: limit)
    }

    public func hit(from event: MXEvent) -> TrscLocalSearchHit? {
        guard let indexable = TrscIndexableEvent(event: event) else { return nil }
        return TrscLocalSearchHit(
            eventId: indexable.eventId,
            roomId: indexable.roomId,
            originServerTs: indexable.originServerTs,
            senderId: indexable.senderId,
            msgType: indexable.msgType,
            isMedia: TrscLocalSearchTypes.mediaMsgTypes.contains(indexable.msgType),
            body: indexable.body,
            mediaUrl: indexable.mediaUrl,
            fileName: indexable.fileName,
            byteSize: indexable.byteSize,
            durationMs: indexable.durationMs,
            isVoiceAudio: indexable.isVoiceAudio,
            isAudioContent: indexable.isAudioContent,
            attachmentUrl: indexable.attachmentUrl,
            mimeType: indexable.mimeType
        )
    }

    public func rows(forEventIds eventIds: [String]) async -> [TrscLocalSearchHit] {
        await ensureSetup()
        await engine.setHiddenBefore(hiddenBefore)
        return await engine.rows(forEventIds: eventIds)
    }

    public func oldestEvent(roomId: String) async -> (eventId: String, originServerTs: Int64)? {
        await ensureSetup()
        await engine.setHiddenBefore(hiddenBefore)
        return await engine.oldestEvent(roomId: roomId)
    }

    public func messageCounts(since: Int64) async -> [String: Int] {
        await ensureSetup()
        await engine.setHiddenBefore(hiddenBefore)
        return await engine.messageCounts(since: since)
    }

    public func historyState(roomId: String) async -> TrscSearchHistoryDepth {
        await ensureSetup()
        return await engine.historyState(roomId: roomId)
    }

    public func saveHistoryDepth(roomId: String, token: String?, reachedStart: Bool) async {
        let startGeneration = generation
        await ensureSetup()
        guard generation == startGeneration else { return }
        await engine.saveHistoryDepth(roomId: roomId, token: token, reachedStart: reachedStart)
    }

    public func remove(eventId: String, roomId: String? = nil) async {
        let startGeneration = generation
        await ensureSetup()
        guard generation == startGeneration else { return }
        await engine.remove(eventId: eventId, roomId: roomId, ownerUserId: startedForUserId)
    }

    public func removeEvents(inRoom roomId: String, throughTs: Int64) async {
        await ensureSetup()
        await engine.removeEvents(inRoom: roomId, throughTs: throughTs)
    }

    public func purgeExpired() async -> Int {
        await ensureSetup()
        return await engine.purgeExpired(now: Int64(clamping: TrscSearchRetention.nowMs()))
    }

    public func setHiddenBefore(_ marks: [String: Int64]) {
        hiddenBefore = marks.filter { $0.value > 0 }
        Task { await engine.setHiddenBefore(hiddenBefore) }
    }

    @discardableResult
    func indexHistory(_ event: TrscIndexableEvent, ownerUserId: String?) async -> Bool {
        await indexHistoryAttempt(event, ownerUserId: ownerUserId).indexed
    }

    func indexHistoryAttempt(
        _ event: TrscIndexableEvent,
        ownerUserId: String?
    ) async -> TrscHistoryIndexResult {
        let startGeneration = generation
        await ensureSetup()
        guard generation == startGeneration else {
            return TrscHistoryIndexResult(indexed: false, limitReached: false)
        }
        let now = Int64(clamping: TrscSearchRetention.nowMs())
        if let expires = event.expiresAtMs, expires <= now {
            return TrscHistoryIndexResult(indexed: false, limitReached: false)
        }
        if let mark = hiddenBefore[event.roomId], event.originServerTs <= mark {
            return TrscHistoryIndexResult(indexed: false, limitReached: false)
        }
        await engine.setHiddenBefore(hiddenBefore)
        guard generation == startGeneration else {
            return TrscHistoryIndexResult(indexed: false, limitReached: false)
        }
        let result = await engine.indexResult(event, history: true, ownerUserId: ownerUserId)
        return TrscHistoryIndexResult(indexed: result.indexed, limitReached: result.limitReached)
    }
}

private var trscLocalSearchServiceKey: UInt8 = 0

public extension MXSession {
    @MainActor
    var trscLocalSearchService: TrscLocalSearchService {
        if let existing = objc_getAssociatedObject(self, &trscLocalSearchServiceKey) as? TrscLocalSearchService {
            return existing
        }
        let service = TrscLocalSearchService(session: self)
        objc_setAssociatedObject(self, &trscLocalSearchServiceKey, service, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return service
    }
}
