// 
// Copyright 2020 The Matrix.org Foundation C.I.C
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

import Foundation

/// Errors can be raised by `MXBackgroundSyncService`.
public enum MXBackgroundSyncServiceError: Error {
    case unknown
    case unknownAlgorithm
    case decryptionFailure
}

/// This class can be used to sync in background, keeping the user offline. It does not initiate MXSession or MXCrypto instances.
/// Sync results are written to a MXSyncResponseFileStore.
@objcMembers public class MXBackgroundSyncService: NSObject {
    
    /// Только этапы одного запроса. Обработчик может вызываться на разных очередях при повторах.
    public enum DeliveryStep {
        case cached, synced, fetched
        case stored, skipped
        case waitingForKey
        case clearReady, clearStored, clearSkipped
    }

    private enum Queues {
        static let dispatchQueue: DispatchQueue = .main
    }
    
    private enum Constants {
        static let syncRequestServerTimout: UInt = 0
        static let syncRequestClientTimout: UInt = 20 * 1000
        static let syncRequestPresence: String = "offline"
        /// Pauses between the key backup lookups for an event we have no key for. Another device of
        /// the user uploads a room key 0-10 s after receiving it (`MXKeyBackup`), so a miss right after
        /// the push is often a hit a few seconds later.
        static let keyBackupRetryDelays: [TimeInterval] = [3, 4, 4]
        /// No key backup lookup starts later than this after `event(withEventId:)` was called: a
        /// notification extension has about 30 s per push and still has to build the notification.
        static let keyBackupLookupBudget: TimeInterval = 14
        /// The account data request of `accountDataContent(ofType:completion:)`: short, the push still has to be built.
        static let accountDataRequestTimeout: TimeInterval = 3
    }
    
    private let processingQueue: DispatchQueue
    public let credentials: MXCredentials
    private let syncResponseStoreManager: MXSyncResponseStoreManager
    private let crypto: MXBackgroundCrypto
    private var store: MXStore
    private let restClient: MXRestClient
    private var pushRulesManager: MXBackgroundPushRulesManager
    
    // Mechanism to process one call of event() at a time
    private let asyncTaskQueue: MXAsyncTaskQueue
    
    /// Cached events. Keys are even identifiers.
    private var cachedEvents: [String: MXEvent] = [:]
    
    /// Cached profiles. UserId -> (displayName, avatarUrl)
    private var cachedProfiles: [String: (String?, String?)] = [:]
    
    /// Megolm sessions (`roomId|sessionId`) the key backup lookups already gave up on. The next pushes of
    /// a burst wait in `asyncTaskQueue` behind the first one, so they look the session up once, without retries.
    private var keyBackupMisses: Set<String> = []
    
    /// User account data contents last fetched from the server in this process, by event type. Read and written on
    /// `processingQueue`. A cold process falls back to `MXSyncResponseStore.fetchedAccountData`.
    private var fetchedAccountDataContents: [String: [String: Any]] = [:]
    
    /// See MXSyncResponseStoreManager.syncResponseCacheSizeLimit
    public var syncResponseCacheSizeLimit: Int {
        get {
            syncResponseStoreManager.syncResponseCacheSizeLimit
        } set {
            syncResponseStoreManager.syncResponseCacheSizeLimit = newValue
        }
    }
    
    /// Initializer
    /// - Parameter credentials: account credentials
    public init(
        withCredentials credentials: MXCredentials,
        persistTokenDataHandler: MXRestClientPersistTokenDataHandler? = nil,
        unauthenticatedHandler: MXRestClientUnauthenticatedHandler? = nil
    ) {
        processingQueue = DispatchQueue(label: "MXBackgroundSyncServiceQueue-" + MXTools.generateSecret())
        self.credentials = credentials
        
        asyncTaskQueue = MXAsyncTaskQueue(dispatchQueue: processingQueue,
                                          label: "MXBackgroundSyncServiceQueueEventSerialQueue-" + MXTools.generateSecret())
        
        let syncResponseStore = MXSyncResponseFileStore(withCredentials: credentials)
        syncResponseStoreManager = MXSyncResponseStoreManager(syncResponseStore: syncResponseStore)
        
        let restClient = MXRestClient(
            credentials: credentials,
            unrecognizedCertificateHandler: nil,
            persistentTokenDataHandler: persistTokenDataHandler,
            unauthenticatedHandler: unauthenticatedHandler
        )
        restClient.completionQueue = processingQueue
        self.restClient = restClient
        
        store = MXBackgroundSyncService.makeStore(credentials: credentials)
        
        MXLog.debug("[MXBackgroundSyncService] init: constructing crypto")
        crypto = MXBackgroundCryptoV2(credentials: credentials, restClient: restClient)
        
        pushRulesManager = MXBackgroundPushRulesManager(withCredentials: credentials)
        MXLog.debug("[MXBackgroundSyncService] init complete")
        super.init()
        syncPushRuleManagerWithAccountData()
    }
    
    /// Стор NSE. Если у аккаунта есть база `MXSQLiteStore` (стор сессии приложения — SQLite, iP9), NSE читает её
    /// же (тот же ключ из общего Keychain, файл в app group) и кладёт туда события пушей; иначе — старый путь по
    /// файлам MXFileStore.
    static func makeStore(credentials: MXCredentials) -> MXStore {
        if let userId = credentials.userId, MXSQLiteStore.hasDatabase(forUserId: userId, rootDirectory: nil) {
            let keyProvider = MXSQLiteKeychainKeyProvider(accessGroup: MXSQLiteStore.keychainAccessGroup)
            let store = MXSQLiteStore(forExtensionWithKeyProvider: keyProvider, rootDirectory: nil)
            do {
                try store.openSynchronously(with: credentials)
                MXLog.debug("[MXBackgroundSyncService] makeStore: MXSQLiteStore")
                return store
            } catch {
                MXLog.warning("[MXBackgroundSyncService] makeStore: MXSQLiteStore did not open, using MXFileStore files", context: error)
            }
        }
        return MXBackgroundStore(withCredentials: credentials)
    }

    /// Событие пуша — в ленту SQLite-базы одной строкой между дырами (dP11): чат, открытый из пуша, показывает его
    /// без сети, а синк потом заменит строку на месте. Без SQLite-базы, без `trsc.count` или для незнакомой
    /// комнаты — ничего не делает. Звать с `processingQueue` или из NSE после получения события.
    @discardableResult
    public func storePushEvent(_ event: MXEvent, inRoom roomId: String) -> Bool {
        guard let sqliteStore = store as? MXSQLiteStore, event.hasTrscOrder else {
            return false
        }
        do {
            try sqliteStore.insertPushEvent(event, inRoom: roomId)
            MXLog.debug("[MXBackgroundSyncService] storePushEvent: stored \(String(describing: event.eventId))")
            return true
        } catch {
            MXLog.debug("[MXBackgroundSyncService] storePushEvent: skipped \(String(describing: event.eventId)): \(error.localizedDescription)")
            return false
        }
    }

    /// Fetch event with given event and room identifiers. It performs a sync if the event not found in session store,
    /// and falls back to the /event API when there is nothing to sync from (the main application uses Sliding Sync,
    /// which never stores a /sync token).
    ///
    /// An encrypted event we have no key for is looked up in the server-side key backup, a few times within
    /// `Constants.keyBackupLookupBudget`. If it still cannot be decrypted, it is returned encrypted (`clear` is nil)
    /// so that the caller can still tell who sent it.
    /// - Parameters:
    ///   - eventId: The event identifier for the desired event
    ///   - roomId: The room identifier for the desired event
    ///   - allowSync:Whether to check local stores on every request so that we use up-to-data data from the MXSession store
    ///   - completion: Completion block to be called. Always called in main thread.
    public func event(withEventId eventId: String,
                      inRoom roomId: String,
                      allowSync: Bool = true,
                      completion: @escaping (MXResponse<MXEvent>) -> Void) {
        event(withEventId: eventId, inRoom: roomId, allowSync: allowSync, trace: nil, completion: completion)
    }

    @nonobjc public func event(
        withEventId eventId: String,
        inRoom roomId: String,
        allowSync: Bool = true,
        trace: ((DeliveryStep) -> Void)?,
        completion: @escaping (MXResponse<MXEvent>) -> Void
    ) {
        // Process one request at a time
        let stopwatch = MXStopwatch()
        // Counted from the call, not from the start of processing: a push queued behind another one
        // must not spend its own time budget on lookups.
        let keyBackupDeadline = Date().addingTimeInterval(Constants.keyBackupLookupBudget)
        asyncTaskQueue.async { (taskCompleted) in
            MXLog.debug("[MXBackgroundSyncService] event: Start processing \(eventId) after waiting for \(stopwatch.readable())")
            
            self._event(withEventId: eventId, inRoom: roomId, allowSync: allowSync, keyBackupDeadline: keyBackupDeadline, trace: trace) { response in
                completion(response)
                taskCompleted()
            }
        }
    }
    
    /// Fetch room state for given roomId.
    /// - Parameters:
    ///   - roomId: The room identifier for the desired room.
    ///   - completion: Completion block to be called. Always called in main thread.
    public func roomState(forRoomId roomId: String,
                          completion: @escaping (MXResponse<MXRoomState>) -> Void) {
        MXRoomState.load(from: store,
                         withRoomId: roomId,
                         matrixSession: nil) { (roomState) in
                            guard let roomState = roomState else {
                                Queues.dispatchQueue.async {
                                    completion(.failure(MXBackgroundSyncServiceError.unknown))
                                }
                                return
                            }
                            Queues.dispatchQueue.async {
                                completion(.success(roomState))
                            }
        }
    }
    
    /// Get the profile of a room member.
    ///
    /// This method must be called when the member is not visible in the room state. It happens in case of
    /// lazy loading of room members, not all members are known yet.
    ///
    /// - Parameters:
    ///   - userId: The user id.
    ///   - roomId: The room id.
    ///   - completion: Completion block to be called. Always called in main thread.
    public func profile(ofMember userId: String, inRoom roomId: String, completion: @escaping (MXResponse<(String?, String?)>) -> Void) {
        
        // There is no CS API to get a single member in a room. /members will be expensive in a room with thousands of users.
        // So, use the simplest possible HS API to get the data, the profile API.
        // It will not take into account customised name into the room but that will be better than a Matrix id.
        
        // Check cache first
        if let (displayName, avatarUrl) = cachedProfiles[userId] {
            Queues.dispatchQueue.async {
                completion(.success((displayName, avatarUrl)))
            }
            return
        }
        
        // Else make a request
        restClient.profile(forUser: userId) { (response) in
            Queues.dispatchQueue.async {
                if let (displayName, avatarUrl) = response.value {
                    self.cachedProfiles[userId] = (displayName, avatarUrl)
                }
                completion(response)
            }
        }
    }
    
    /// Check whether the given room is mentions only.
    /// - Parameter roomId: The room identifier to be checked
    /// - Returns: If the room is mentions only.
    public func isRoomMentionsOnly(_ roomId: String) -> Bool {
        return pushRulesManager.isRoomMentionsOnly(roomId)
    }
    
    /// Fetch the summary for the given room identifier.
    /// - Parameter roomId: The room identifier to fetch.
    /// - Returns: Summary of room.
    public func roomSummary(forRoomId roomId: String) -> MXRoomSummaryProtocol? {
        let summary = store.roomSummaryStore.summary(ofRoom: roomId)
        return syncResponseStoreManager.roomSummary(forRoomId: roomId, using: summary)
    }
    
    /// Fetch push rule matching an event.
    /// - Parameters:
    ///   - event: The event to be matched.
    ///   - roomState: Room state.
    /// - Returns: Push rule matching the event.
    public func pushRule(matching event: MXEvent, roomState: MXRoomState) -> MXPushRule? {
        guard let currentUserId = credentials.userId else { return nil }
        return pushRulesManager.pushRule(matching: event,
                                         roomState: roomState,
                                         currentUserDisplayName:  roomState.members.member(withUserId: currentUserId)?.displayname)
    }
    
    /// Fetch room account data for given roomId.
    /// - Parameters:
    ///   - roomId: The room identifier for the desired room.
    ///   - completion: Completion block to be called. Always called in main thread.
    public func roomAccountData(forRoomId roomId: String,
                                completion: @escaping (MXResponse<MXRoomAccountData>) -> Void) {
        processingQueue.async {
            guard let accountData = self.store.accountData?(ofRoom: roomId) else {
                Queues.dispatchQueue.async {
                    completion(.failure(MXBackgroundSyncServiceError.unknown))
                }
                return
            }
            
            Queues.dispatchQueue.async {
                completion(.success(accountData))
            }
        }
    }
    
    /// Fetch the content of the user account data event of the given type from the homeserver.
    ///
    /// The main application runs Sliding Sync, so this service never syncs the account data, and the MXSession store
    /// snapshot it loaded once at init goes stale in a warm extension. One `GET /account_data/{type}` per call, within
    /// `Constants.accountDataRequestTimeout`, gives the current value. It is kept in memory and in
    /// `MXSyncResponseStore.fetchedAccountData` (not in its `accountData`, which feeds the push rules), and stands in
    /// when the request fails or runs out of time. An account without such event gets nil.
    /// - Parameters:
    ///   - type: The account data event type.
    ///   - completion: Called once, in main thread, with the event content, or nil when the server has no event of
    ///     this type, or the request failed and the cache has none either.
    public func accountDataContent(ofType type: String, completion: @escaping ([String: Any]?) -> Void) {
        processingQueue.async {
            // Every callback below runs on `processingQueue` (the rest client's completion queue), so `isFinished`
            // needs no lock.
            var isFinished = false
            var operation: MXHTTPOperation?
            let finish: ([String: Any]?, String) -> Void = { content, source in
                guard !isFinished else { return }
                isFinished = true
                MXLog.debug("[MXBackgroundSyncService] accountDataContent: \(type) from \(source), found: \(content != nil)")
                Queues.dispatchQueue.async {
                    completion(content)
                }
            }
            
            let timeout: TimeInterval = Constants.accountDataRequestTimeout
            operation = self.restClient.accountData(ofType: type, timeout: timeout, success: { content in
                guard !isFinished else { return }
                let fresh: [String: Any]? = content as? [String: Any]
                self.cacheAccountDataContent(fresh, ofType: type)
                finish(fresh, "server")
            }, failure: { error in
                guard !isFinished else { return }
                if let nsError = error as NSError?, let mxError = MXError(nsError: nsError), mxError.errcode == kMXErrCodeStringNotFound {
                    // The server has no event of this type: whatever the cache holds is gone.
                    self.cacheAccountDataContent(nil, ofType: type)
                    finish(nil, "server (none)")
                    return
                }
                finish(self.cachedAccountDataContent(ofType: type), "cache, request failed")
            })
            // No retries: the extension has a few seconds for the whole push.
            operation?.maxNumberOfTries = 1
            
            self.processingQueue.asyncAfter(deadline: .now() + timeout) {
                guard !isFinished else { return }
                operation?.cancel()
                finish(self.cachedAccountDataContent(ofType: type), "cache, request timed out")
            }
        }
    }
    
    /// The content of the user account data event of the given type last fetched from the server: from this process,
    /// else from the sync response store. Call on `processingQueue`.
    private func cachedAccountDataContent(ofType type: String) -> [String: Any]? {
        if let content = fetchedAccountDataContents[type] {
            return content
        }
        let stored: [String: Any]? = syncResponseStoreManager.syncResponseStore.fetchedAccountData
        guard let content = stored?[type] as? [String: Any] else {
            return nil
        }
        fetchedAccountDataContents[type] = content
        return content
    }
    
    /// Keep the content fetched from the server, or drop the type when the server has none. Call on `processingQueue`.
    private func cacheAccountDataContent(_ content: [String: Any]?, ofType type: String) {
        fetchedAccountDataContents[type] = content
        let store: MXSyncResponseStore = syncResponseStoreManager.syncResponseStore
        var stored: [String: Any] = store.fetchedAccountData ?? [:]
        if let content = content {
            stored[type] = content
        } else {
            guard stored[type] != nil else { return }
            stored.removeValue(forKey: type)
        }
        store.fetchedAccountData = stored
    }
    
    public func readMarkerEvent(forRoomId roomId: String, completion: @escaping (MXResponse<MXEvent>) -> Void) {
        roomAccountData(forRoomId: roomId) { [weak self] response in
            guard let self = self else { return }
            
            switch response {
            case .failure(let error):
                completion(.failure(error))
                return
            case .success(let roomAccountData):
                // `readMarkerEventId` is imported as `String!`. A room has account data without
                // m.fully_read when only its tags were set (pinned, archived) and reading only sends m.read.
                guard let readMarkerEventId = roomAccountData.readMarkerEventId else {
                    completion(.failure(MXBackgroundSyncServiceError.unknown))
                    return
                }
                self._event(withEventId: readMarkerEventId, inRoom: roomId, allowSync: false, completion: completion)
            }
        }
    }
    
    //  MARK: - Private
    
    /// - Parameter keyBackupDeadline: when set, an event we have no key for is looked up in the key backup
    ///   until this date, and returned still encrypted if that fails too. When nil, it is a decryption failure.
    private func _event(withEventId eventId: String,
                        inRoom roomId: String,
                        allowSync: Bool,
                        keyBackupDeadline: Date? = nil,
                        trace: ((DeliveryStep) -> Void)? = nil,
                        completion: @escaping (MXResponse<MXEvent>) -> Void) {
        MXLog.debug("[MXBackgroundSyncService] fetchEvent: \(eventId). allowSync: \(allowSync)")
        
        // Check local stores on every request so that we use up-to-data data from the MXSession store
        if allowSync {
            updateBackgroundServiceStoresIfNeeded()
        }
        
        // Событие уже могло попасть в базу до получения ключа. Обновляем его до выдачи результата NSE.
        let pushStore = keyBackupDeadline == nil ? nil : store as? MXSQLiteStore
        func completeDecryption(_ event: MXEvent) {
            if event.clear != nil {
                trace?(.clearReady)
            }
            self.processingQueue.async {
                if event.clear != nil, let pushStore {
                    let updated = pushStore.savePushDecryption(event, inRoom: roomId)
                    trace?(updated ? .clearStored : .clearSkipped)
                }
                Queues.dispatchQueue.async {
                    completion(.success(event))
                }
            }
        }

        /// Inline function to handle decryption failure
        func handleDecryptionFailure(forEvent event: MXEvent, withError error: Error?) {
            trace?(.waitingForKey)
            if allowSync {
                MXLog.debug("[MXBackgroundSyncService] fetchEvent: Launch a background sync.")
                self.launchBackgroundSync(forEventId: eventId, roomId: roomId, keyBackupDeadline: keyBackupDeadline, trace: trace, completion: completion)
            } else if let keyBackupDeadline = keyBackupDeadline {
                MXLog.debug("[MXBackgroundSyncService] fetchEvent: Do not sync anymore. Look up the key in the key backup.")
                self.decryptUsingKeyBackup(event, attempt: 0, deadline: keyBackupDeadline) { decrypted in
                    if !decrypted {
                        MXLog.debug("[MXBackgroundSyncService] fetchEvent: No key for \(eventId), returning it encrypted.")
                        if let missKey = MXBackgroundSyncService.keyBackupMissKey(for: event) {
                            self.keyBackupMisses.insert(missKey)
                        }
                    }
                    completeDecryption(event)
                }
            } else {
                MXLog.debug("[MXBackgroundSyncService] fetchEvent: Do not sync anymore.")
                Queues.dispatchQueue.async {
                    completion(.failure(error ?? MXBackgroundSyncServiceError.decryptionFailure))
                }
            }
        }

        /// Inline function to handle encryption for event, either from cache or from the backend
        /// - Parameter event: The event to be handled
        func handleEncryption(forEvent event: MXEvent) {
            if !event.isEncrypted {
                //  not encrypted, go on processing
                MXLog.debug("[MXBackgroundSyncService] fetchEvent: Event not encrypted.")
                Queues.dispatchQueue.async {
                    completion(.success(event))
                }
                return
            }
            
            //  encrypted
            if event.clear != nil {
                //  already decrypted
                MXLog.debug("[MXBackgroundSyncService] fetchEvent: Event already decrypted.")
                completeDecryption(event)
                return
            }
            
            //  should decrypt it first
            if crypto.canDecryptEvent(event) {
                //  we have keys to decrypt the event
                MXLog.debug("[MXBackgroundSyncService] fetchEvent: Event needs to be decrpyted, and we have the keys to decrypt it.")
                
                do {
                    try crypto.decryptEvent(event)
                    completeDecryption(event)
                } catch let error {
                    MXLog.debug("[MXBackgroundSyncService] fetchEvent: Decryption failed even crypto claimed it has the keys.")
                    handleDecryptionFailure(forEvent: event, withError: error)
                }
            } else {
                //  we don't have keys to decrypt the event
                MXLog.debug("[MXBackgroundSyncService] fetchEvent: Event needs to be decrypted, but we don't have the keys to decrypt it.")
                handleDecryptionFailure(forEvent: event, withError: nil)
            }
        }
        
        //  check if we've fetched the event before
        if let cachedEvent = self.cachedEvents[eventId] {
            trace?(.cached)
            //  use cached event
            handleEncryption(forEvent: cachedEvent)
        } else {
            //  do not call the /event api and just check if the event exists in the store
            let event = syncResponseStoreManager.event(withEventId: eventId, inRoom: roomId)
                // Disable read access to MXSession store because it consumes too much RAM
                // and RAM is limited when running an app extension
                // TODO: Find a way to reuse MXSession store data
                //?? store.event(withEventId: eventId, inRoom: roomId)
            
            if let event = event {
                trace?(.synced)
                MXLog.debug("[MXBackgroundSyncService] fetchEvent: We have the event in stores.")
                //  cache this event
                self.cachedEvents[eventId] = event
                
                //  handle encryption for this event
                handleEncryption(forEvent: event)
            } else if allowSync {
                MXLog.debug("[MXBackgroundSyncService] fetchEvent: We don't have the event in stores. Launch a background sync to fetch it.")
                self.launchBackgroundSync(forEventId: eventId, roomId: roomId, keyBackupDeadline: keyBackupDeadline, trace: trace, completion: completion)
            } else {
                // Final fallback, try with /event API
                MXLog.debug("[MXBackgroundSyncService] fetchEvent: We still don't have the event in stores. Try with /event API")
                
                restClient.event(withEventId: eventId, inRoom: roomId) { [weak self] (response) in
                    
                    guard let self = self else {
                        MXLog.debug("[NotificationService] fetchEvent: /event API returned too late successfully.")
                        return
                    }
                    
                    switch response {
                        case .success(let event):
                            trace?(.fetched)
                            MXLog.debug("[MXBackgroundSyncService] fetchEvent: We got the event from /event API")
                            
                            //  the room is in the path, decryption and the notification need it on the event
                            if event.roomId == nil {
                                event.roomId = roomId
                            }
                            
                            //  cache this event
                            self.cachedEvents[eventId] = event

                            // TRSC dP11: /event отдаёт `trsc.count` — событие встаёт в ленту базы до синка.
                            let stored = self.storePushEvent(event, inRoom: roomId)
                            trace?(stored ? .stored : .skipped)

                            //  handle encryption for this event
                            handleEncryption(forEvent: event)
                            
                        case .failure(let error):
                            MXLog.debug("[MXBackgroundSyncService] fetchEvent: Failed to fetch event \(eventId)")
                            Queues.dispatchQueue.async {
                                completion(.failure(error))
                            }
                    }
                }
            }
        }
    }
    
    /// Imports the event's room key from the key backup and decrypts the event, retrying with
    /// `Constants.keyBackupRetryDelays` until `deadline` while the session may still appear in the backup.
    /// - Parameter completion: called with whether the event got decrypted.
    private func decryptUsingKeyBackup(_ event: MXEvent,
                                       attempt: Int,
                                       deadline: Date,
                                       completion: @escaping (Bool) -> Void) {
        Task {
            //  the main application may have received the key meanwhile (it keeps syncing for a while
            //  in the background), it is in the shared crypto store then
            if attempt > 0, self.decryptIfPossible(event) {
                completion(true)
                return
            }
            let lookup = await self.crypto.importRoomKeyFromBackup(for: event)
            if lookup == .imported, self.decryptIfPossible(event) {
                MXLog.debug("[MXBackgroundSyncService] decryptUsingKeyBackup: Decrypted \(String(describing: event.eventId)) with a key from the key backup, attempt \(attempt)")
                completion(true)
                return
            }
            //  no backup key, a replaced backup: waiting would only hold up the pushes queued behind this one
            guard lookup == .notYetAvailable else {
                MXLog.debug("[MXBackgroundSyncService] decryptUsingKeyBackup: The key backup cannot decrypt \(String(describing: event.eventId)), not retrying")
                completion(false)
                return
            }
            if let missKey = MXBackgroundSyncService.keyBackupMissKey(for: event), self.keyBackupMisses.contains(missKey) {
                MXLog.debug("[MXBackgroundSyncService] decryptUsingKeyBackup: An earlier push already waited for the session of \(String(describing: event.eventId)), not retrying")
                completion(false)
                return
            }
            guard attempt < Constants.keyBackupRetryDelays.count else {
                completion(false)
                return
            }
            let delay = Constants.keyBackupRetryDelays[attempt]
            guard Date().addingTimeInterval(delay) < deadline else {
                MXLog.debug("[MXBackgroundSyncService] decryptUsingKeyBackup: Out of time after attempt \(attempt)")
                completion(false)
                return
            }
            self.processingQueue.asyncAfter(deadline: .now() + delay) {
                self.decryptUsingKeyBackup(event, attempt: attempt + 1, deadline: deadline, completion: completion)
            }
        }
    }
    
    private static func keyBackupMissKey(for event: MXEvent) -> String? {
        guard let roomId = event.roomId, let sessionId = event.content["session_id"] as? String else {
            return nil
        }
        return roomId + "|" + sessionId
    }
    
    private func decryptIfPossible(_ event: MXEvent) -> Bool {
        guard crypto.canDecryptEvent(event) else {
            return false
        }
        do {
            try crypto.decryptEvent(event)
            return true
        } catch {
            return false
        }
    }
    
    private func launchBackgroundSync(forEventId eventId: String,
                                      roomId: String,
                                      keyBackupDeadline: Date?,
                                      trace: ((DeliveryStep) -> Void)?,
                                      completion: @escaping (MXResponse<MXEvent>) -> Void) {
            
        guard let eventStreamToken = syncResponseStoreManager.nextSyncToken() ?? store.eventStreamToken else {
            // A Sliding Sync session never stores a /sync token, so there is never anything to sync
            // from. Fetch the event alone instead, and decrypt it with the keys the main
            // application put into the shared crypto store.
            MXLog.debug("[MXBackgroundSyncService] launchBackgroundSync: No /sync token. Fetch the event with /event API.")
            self._event(withEventId: eventId, inRoom: roomId, allowSync: false, keyBackupDeadline: keyBackupDeadline, trace: trace, completion: completion)
            return
        }
        
        MXLog.debug("[MXBackgroundSyncService] launchBackgroundSync: start from token \(eventStreamToken)")
        
        restClient.sync(fromToken: eventStreamToken,
                        serverTimeout: Constants.syncRequestServerTimout,
                        clientTimeout: Constants.syncRequestClientTimout,
                        setPresence: Constants.syncRequestPresence,
                        filterId: store.syncFilterId ?? nil) { [weak self] (response) in
            switch response {
            case .success(let syncResponse):
                guard let self = self else {
                    MXLog.debug("[MXBackgroundSyncService] launchBackgroundSync: MXRestClient.syncFromToken returned too late successfully")
                    Queues.dispatchQueue.async {
                        completion(.failure(MXBackgroundSyncServiceError.unknown))
                    }
                    return
                }

                Task {
                    await self.handleSyncResponse(syncResponse, syncToken: eventStreamToken)
                    
                    if let event = self.syncResponseStoreManager.event(withEventId: eventId, inRoom: roomId),
                       !self.crypto.canDecryptEvent(event),
                       (syncResponse.toDevice?.events ?? []).count > 0 {
                        // Событие уже пришло. Следующий синк ждёт ключ, а не само сообщение.
                        trace?(.synced)
                        if event.isEncrypted && event.clear == nil {
                            trace?(.waitingForKey)
                        }
                        self.launchBackgroundSync(forEventId: eventId, roomId: roomId, keyBackupDeadline: keyBackupDeadline, trace: trace, completion: completion)
                    } else {
                        //  do not allow to sync anymore
                        self._event(withEventId: eventId, inRoom: roomId, allowSync: false, keyBackupDeadline: keyBackupDeadline, trace: trace, completion: completion)
                    }
                }
            case .failure(let error):
                guard let self = self else {
                    MXLog.debug("[MXBackgroundSyncService] launchBackgroundSync: MXRestClient.syncFromToken returned too late with error: \(String(describing: error))")
                    Queues.dispatchQueue.async {
                        completion(.failure(error))
                    }
                    return
                }
                MXLog.debug("[MXBackgroundSyncService] launchBackgroundSync: MXRestClient.syncFromToken returned with error: \(String(describing: error))")
                //  the /event API still knows the event, e.g. when the stored /sync token is too old to sync from
                self._event(withEventId: eventId, inRoom: roomId, allowSync: false, keyBackupDeadline: keyBackupDeadline, trace: trace, completion: completion)
            }
        }
    }
    
    private func handleSyncResponse(_ syncResponse: MXSyncResponse, syncToken: String) async {
        MXLog.debug("""
            [MXBackgroundSyncService] handleSyncResponse: \
            Received \(syncResponse.rooms?.join?.count ?? 0) joined rooms, \
            \(syncResponse.rooms?.invite?.count ?? 0) invited rooms, \
            \(syncResponse.rooms?.leave?.count ?? 0) left rooms, \
            \(syncResponse.toDevice?.events.count ?? 0) toDevice events.
            """)
        
        if let accountData = syncResponse.accountData {
            pushRulesManager.handleAccountData(accountData)
        }
        syncResponseStoreManager.updateStore(with: syncResponse, syncToken: syncToken)
        
        await crypto.handleSyncResponse(syncResponse)
        
        if MXSDKOptions.sharedInstance().autoAcceptRoomInvites,
           let invitedRooms = syncResponse.rooms?.invite {
            invitedRooms.forEach { roomId, roomSync in
                MXLog.debug("[MXBackgroundSyncService] handleSyncResponse: Auto-accepting room invite for \(roomId)")
                restClient.joinRoom(roomId) { response in
                    switch response {
                    case .success:
                        MXLog.debug("[MXBackgroundSyncService] handleSyncResponse: Joined room: \(roomId)")
                    case .failure(let error):
                        MXLog.error("[MXBackgroundSyncService] handleSyncResponse: Failed to join room", context: [
                            "error": error,
                            "room_id": roomId
                        ])
                    }
                }
            }
        }
        
        MXLog.debug("[MXBackgroundSyncService] handleSyncResponse: Next sync token: \(syncResponse.nextBatch)")
    }
    
    private func updateBackgroundServiceStoresIfNeeded() {
        if store is MXSQLiteStore {
            // База общая с приложением и читается живьём: пересоздавать стор незачем. NSE под Sliding Sync сам не
            // синкает, так что сверять токены с кешем ответов синка тоже не с чем.
            syncPushRuleManagerWithAccountData()
            return
        }
        var outdatedStore = false
        
        // Check self.store data is in-sync with MXSession store data
        // by checking that the event stream token we have in memory is the same that in the last version of MXSession store
        let eventStreamToken = store.eventStreamToken
 
        let upToDateStore = MXBackgroundStore(withCredentials: credentials)
        let upToDateEventStreamToken = upToDateStore.eventStreamToken
        if eventStreamToken != upToDateEventStreamToken {
            // MXSession continued to work in parallel with the background sync service
            // MXSession has updated its stream token. We need to use it
            MXLog.debug("[MXBackgroundSyncService] updateBackgroundServiceStoresIfNeeded: Update MXBackgroundStore. Wrong sync token: \(String(describing: eventStreamToken)) instead of \(String(describing: upToDateEventStreamToken))")
            store = upToDateStore
            outdatedStore = true
        }
        
        if let cachedSyncResponseSyncToken = syncResponseStoreManager.syncToken() {
            if upToDateEventStreamToken != cachedSyncResponseSyncToken {
                // syncResponseStore has obsolete data. Reset it
                MXLog.debug("[MXBackgroundSyncService] updateBackgroundServiceStoresIfNeeded: Update MXSyncResponseStoreManager. Wrong sync token: \(String(describing: cachedSyncResponseSyncToken)) instead of \(String(describing: upToDateEventStreamToken))")
                outdatedStore = true
            }
            
            if outdatedStore {
                MXLog.debug("[MXBackgroundSyncService] updateBackgroundServiceStoresIfNeeded: Mark MXSyncResponseStoreManager data as outdated. Its sync token was \(String(describing: cachedSyncResponseSyncToken))")
                syncResponseStoreManager.markDataOutdated()
            }
        }
        
        syncPushRuleManagerWithAccountData()
    }
    
    /// Feed the push rules manager with the sync response cache when it holds `m.push_rules`, else with the MXSession
    /// store snapshot. Under Sliding Sync this service never syncs, so the cache may hold other events only.
    private func syncPushRuleManagerWithAccountData() {
        if let accountData = syncResponseStoreManager.syncResponseStore.accountData,
           Self.hasPushRules(accountData) {
            pushRulesManager.handleAccountData(accountData)
        } else if let accountData = store.userAccountData ?? nil {
            pushRulesManager.handleAccountData(accountData)
        } else if let accountData = syncResponseStoreManager.syncResponseStore.accountData {
            pushRulesManager.handleAccountData(accountData)
        }
    }
    
    private static func hasPushRules(_ accountData: [String: Any]) -> Bool {
        guard let parsed = MXAccountData(accountData: accountData) else {
            return false
        }
        return parsed.accountData(forEventType: kMXAccountDataTypePushRules) != nil
    }
}
