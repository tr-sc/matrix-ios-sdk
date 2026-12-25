//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Finds rooms the local store still says we are joined to but the homeserver no longer has.
/// The server answer is the only proof: a missing room in a sliding-sync list can be a temporary
/// failure, a proxy page or a deleted room. A room is hidden only after two matching answers and
/// a confirmation from our own membership event.
///
/// The room keeps its history. Its summary goes to `leave` and gets a marker in `others`; the
/// client hides such rooms from lists and does not reuse them when opening a direct chat. The
/// marker is also what lets a later SDK version take over the same state without new storage.
@objc
public final class MXGoneRoomsManager: NSObject {
    public static let roomMarkerKey = "org.matrix.trsc.gone"

    private static let minimumCheckInterval: TimeInterval = 30
    private static let repeatAfter: TimeInterval = 30
    private static let maxPresenceChecks = 5

    private enum Presence {
        case joined
        case left
        case notAMember
        case unknown
    }

    private weak var session: MXSession?
    private var observers: [NSObjectProtocol] = []
    private var checking = false
    private var lastCheckAt: Date?
    private var retryWork: DispatchWorkItem?
    private var suspects: [String: Date] = [:]
    private var arrivedDuringCheck: Set<String> = []
    private var confirmedToCheck: Set<String> = []
    private var presenceSample: [String] = []
    private var presenceIndex = 0
    private var presenceResults: [String: Presence] = [:]

    @objc public init(session: MXSession) {
        self.session = session
        super.init()

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .mxSessionDidSync,
            object: session,
            queue: .main
        ) { [weak self] _ in
            self?.syncDidComplete()
        })
        observers.append(center.addObserver(
            forName: .mxEventDidChangeSentState,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let event = notification.object as? MXEvent,
                  event.sentState == MXEventSentStateFailed,
                  let roomId = event.roomId,
                  let error = event.sentError,
                  self.session?.room(withRoomId: roomId) != nil,
                  Self.mayMeanGone(error as NSError)
            else { return }
            self.scheduleCheck()
        })
        observers.append(center.addObserver(
            forName: .mxRoomSummaryDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let summary = notification.object as? MXRoomSummary,
                  summary.mxSession === self.session
            else { return }
            self.summaryDidChange(summary)
        })
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        retryWork?.cancel()
    }

    /// True only for a room explicitly hidden as gone. A room the user really left is not this.
    @objc(isRoomGoneWithRoomId:)
    public func isRoomGone(roomId: String) -> Bool {
        guard let summary = session?.roomSummary(withRoomId: roomId) else { return false }
        return summary.membership == .leave && hasMarker(summary)
    }

    // MARK: - Triggers

    private func syncDidComplete() {
        guard let session, session.state != .closed else { return }
        if shouldCheck() {
            scheduleCheck()
        }
    }

    private func scheduleCheck() {
        guard let session, session.state != .closed, !checking else { return }

        let now = Date()
        if let last = lastCheckAt {
            let delay = Self.minimumCheckInterval - now.timeIntervalSince(last)
            if delay > 0 {
                scheduleRetry(after: delay)
                return
            }
        }

        checking = true
        lastCheckAt = now
        retryWork?.cancel()
        retryWork = nil

        scheduleCheckIfNeeded()
    }

    private func scheduleCheckIfNeeded() {
        guard let session, session.state != .closed,
              let restClient = session.matrixRestClient
        else {
            finishCheck()
            return
        }

        let initialLocal = localJoinedRoomIds()
        let initialGone = goneRoomIds()
        restClient.joinedRooms(success: { [weak self] rooms in
            DispatchQueue.main.async {
                guard let self else { return }
                self.handleJoinedRooms(rooms, initialLocal: initialLocal, initialGone: initialGone)
            }
        }, failure: { [weak self] _ in
            DispatchQueue.main.async {
                self?.finishCheck()
            }
        })
    }

    private func scheduleRetry(after delay: TimeInterval) {
        guard retryWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retryWork = nil
            self.scheduleCheck()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: work)
    }

    private func finishCheck() {
        checking = false
        arrivedDuringCheck.removeAll()
        confirmedToCheck.removeAll()
        presenceSample.removeAll()
        presenceResults.removeAll()
        presenceIndex = 0
        if !suspects.isEmpty {
            scheduleRetry(after: Self.repeatAfter)
        }
    }

    // MARK: - Server answers

    private func handleJoinedRooms(
        _ rooms: [String]?,
        initialLocal: Set<String>,
        initialGone: Set<String>
    ) {
        guard let session, session.state != .closed, let rooms else {
            finishCheck()
            return
        }
        let listed = Set(rooms)

        let back = initialGone.intersection(listed)
        if !back.isEmpty {
            markBack(back)
        }

        let currentLocal = localJoinedRoomIds()
        let stableLocal = initialLocal.intersection(currentLocal)
        let missing = stableLocal.subtracting(listed)
        let now = Date()

        for roomId in missing where suspects[roomId] == nil {
            suspects[roomId] = now
        }
        suspects = suspects.filter { missing.contains($0.key) }

        let confirmed = Set(missing.filter { roomId in
            guard let first = suspects[roomId] else { return false }
            return now.timeIntervalSince(first) >= Self.repeatAfter
        })

        guard !confirmed.isEmpty else {
            finishCheck()
            return
        }

        confirmedToCheck = confirmed
        presenceSample = Array(confirmed.prefix(Self.maxPresenceChecks))
        presenceResults = [:]
        presenceIndex = 0
        checkNextPresence()
    }

    private func checkNextPresence() {
        guard presenceIndex < presenceSample.count else {
            handlePresenceResults()
            return
        }
        let roomId = presenceSample[presenceIndex]
        fetchPresence(roomId: roomId) { [weak self] presence in
            DispatchQueue.main.async {
                guard let self else { return }
                self.presenceResults[roomId] = presence
                self.presenceIndex += 1
                self.checkNextPresence()
            }
        }
    }

    private func handlePresenceResults() {
        let confirmed = confirmedToCheck
        var toHide: Set<String>

        if confirmed.count <= Self.maxPresenceChecks {
            toHide = Set(presenceResults.filter { $0.value == .notAMember }.keys)
            let resolved = confirmed.subtracting(Set(presenceResults.filter { $0.value == .unknown }.keys))
            resolveSuspects(resolved)
        } else if presenceResults.values.allSatisfy({ $0 == .notAMember || $0 == .left }) {
            let left = Set(presenceResults.filter { $0.value == .left }.keys)
            toHide = confirmed.subtracting(left)
            resolveSuspects(confirmed)
        } else {
            let resolved = Set(presenceResults.filter { $0.value == .joined || $0.value == .left }.keys)
            resolveSuspects(resolved)
            finishCheck()
            return
        }

        toHide.subtract(arrivedDuringCheck)
        if !toHide.isEmpty {
            markGone(toHide)
        }
        finishCheck()
    }

    private func fetchPresence(roomId: String, completion: @escaping (Presence) -> Void) {
        guard let session, let restClient = session.matrixRestClient,
              let userId = session.myUserId
        else {
            completion(.unknown)
            return
        }

        restClient.stateEvent(
            ofRoom: roomId,
            eventType: "m.room.member",
            stateKey: userId,
            success: { event in
                guard let event,
                      let content = event["content"] as? [String: Any],
                      let membership = content["membership"] as? String
                else {
                    completion(.unknown)
                    return
                }
                switch membership {
                case "leave", "ban":
                    completion(.left)
                case "join", "invite", "knock":
                    completion(.joined)
                default:
                    completion(.unknown)
                }
            },
            failure: { error in
                if let error, Self.isNotAMember(error) {
                    completion(.notAMember)
                } else {
                    completion(.unknown)
                }
            }
        )
    }

    private static func isNotAMember(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard let response = MXHTTPOperation.urlResponse(fromError: nsError),
              let mxError = MXError(nsError: nsError)
        else { return false }
        if response.statusCode == 403 && mxError.errcode == kMXErrCodeStringForbidden {
            return true
        }
        if response.statusCode == 404 && mxError.errcode == kMXErrCodeStringNotFound {
            return true
        }
        return false
    }

    private static func mayMeanGone(_ error: NSError) -> Bool {
        if let response = MXHTTPOperation.urlResponse(fromError: error),
           response.statusCode == 403 || response.statusCode == 404 || response.statusCode == 500 {
            return true
        }
        if let errcode = MXError(nsError: error)?.errcode,
           errcode == kMXErrCodeStringForbidden || errcode == kMXErrCodeStringNotFound {
            return true
        }
        return false
    }

    // MARK: - Local state

    private func shouldCheck() -> Bool {
        if !goneRoomIds().isEmpty { return true }
        let active = localActiveRoomIds()
        guard !active.isEmpty else { return false }
        if let state = session?.roomListState {
            return active.count > Int(state.total)
        }
        return true
    }

    private func localActiveRoomIds() -> Set<String> {
        Set((session?.rooms ?? []).compactMap { room in
            guard let summary = room.summary,
                  summary.membership == .join || summary.membership == .invite,
                  summary.membershipTransitionState != .leaving,
                  summary.membershipTransitionState != .left
            else { return nil }
            return room.roomId
        })
    }

    private func localJoinedRoomIds() -> Set<String> {
        Set((session?.rooms ?? []).compactMap { room in
            guard let summary = room.summary,
                  summary.membership == .join,
                  summary.membershipTransitionState != .leaving,
                  summary.membershipTransitionState != .left
            else { return nil }
            return room.roomId
        })
    }

    private func goneRoomIds() -> Set<String> {
        Set((session?.rooms ?? []).compactMap { room in
            guard let summary = room.summary,
                  summary.membership == .leave,
                  hasMarker(summary)
            else { return nil }
            return room.roomId
        })
    }

    private func hasMarker(_ summary: MXRoomSummary) -> Bool {
        (summary.others?[Self.roomMarkerKey] as? NSNumber)?.boolValue == true
    }

    private func setMarker(_ summary: MXRoomSummary, gone: Bool) {
        let others = summary.others ?? NSMutableDictionary()
        if gone {
            others[Self.roomMarkerKey] = NSNumber(value: true)
        } else {
            others.removeObject(forKey: Self.roomMarkerKey)
        }
        summary.others = others
    }

    private func markGone(_ roomIds: Set<String>) {
        guard let session else { return }
        for roomId in roomIds {
            guard let summary = session.roomSummary(withRoomId: roomId),
                  summary.membership == .join
            else { continue }
            setMarker(summary, gone: true)
            summary.membership = .leave
            summary.save(true)
            NotificationCenter.default.post(name: .mxRoomSummaryDidChange, object: summary)
        }
        MXLog.info("[MXGoneRoomsManager] hidden gone rooms: \(roomIds.count)")
    }

    private func markBack(_ roomIds: Set<String>) {
        guard let session else { return }
        for roomId in roomIds {
            guard let summary = session.roomSummary(withRoomId: roomId) else { continue }
            setMarker(summary, gone: false)
            if summary.membership == .leave {
                summary.membership = .join
            }
            summary.save(true)
            NotificationCenter.default.post(name: .mxRoomSummaryDidChange, object: summary)
        }
    }

    private func summaryDidChange(_ summary: MXRoomSummary) {
        if summary.membership == .join || summary.membership == .invite {
            if checking {
                arrivedDuringCheck.insert(summary.roomId)
            }
            if hasMarker(summary) {
                setMarker(summary, gone: false)
                summary.save(true)
            }
        }
    }

    private func resolveSuspects(_ roomIds: Set<String>) {
        for roomId in roomIds {
            suspects.removeValue(forKey: roomId)
        }
    }
}
