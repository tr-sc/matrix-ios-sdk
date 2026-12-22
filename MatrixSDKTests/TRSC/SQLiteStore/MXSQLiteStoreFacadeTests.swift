//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import MatrixSDK
import ObjectiveC
import XCTest

/// Фасад `MXSQLiteStore`: каждый метод контракта кем-то реализован, открытие, самовосстановление, удаление.
final class MXSQLiteStoreFacadeTests: XCTestCase {
    private var sandbox: MXSQLiteTestSandbox!
    private let userId = "@facade-\(UUID().uuidString):example.org"

    override func setUp() {
        super.setUp()
        sandbox = MXSQLiteTestSandbox(name)
    }

    override func tearDown() {
        sandbox.remove()
        super.tearDown()
    }

    private func makeStore(readOnly: Bool = false) -> MXSQLiteStore {
        MXSQLiteStore(keyProvider: sandbox.keys, rootDirectory: sandbox.directory, readOnly: readOnly)
    }

    private func credentials() -> MXCredentials {
        MXCredentials(homeServer: "https://example.org", userId: userId, accessToken: "token")
    }

    private func open(_ store: MXSQLiteStore) throws {
        let done = expectation(description: "open")
        var openError: Error?
        store.open(with: credentials(), onComplete: { done.fulfill() }, failure: { error in
            openError = error
            done.fulfill()
        })
        wait(for: [done], timeout: 10)
        if let openError {
            throw openError
        }
    }

    private func pendingMessage(id: String, room: String) throws -> MXEvent {
        let outgoing = try XCTUnwrap(MXEvent(fromJSON: [
            "event_id": id,
            "room_id": room,
            "sender": userId,
            "type": "m.room.message",
            "origin_server_ts": 1_700_000_000_000,
            "content": ["msgtype": "m.text", "body": "pending"]
        ]))
        outgoing.sentState = MXEventSentStateFailed
        return outgoing
    }

    // MARK: - Every method of the contract has an owner

    private func selectors(of proto: Protocol) -> [Selector] {
        var result: [Selector] = []
        for required in [true, false] {
            var count: UInt32 = 0
            guard let methods = protocol_copyMethodDescriptionList(proto, required, true, &count) else { continue }
            for index in 0..<Int(count) {
                if let name = methods[index].name {
                    result.append(name)
                }
            }
            free(methods)
        }
        return result
    }

    func testStoreRespondsToEveryMethodOfMXStoreAndMXTimelineStore() {
        let store = makeStore()
        XCTAssertTrue(store.conforms(to: MXStore.self))
        XCTAssertTrue(store.conforms(to: MXTimelineStore.self))

        let all = selectors(of: MXStore.self) + selectors(of: MXTimelineStore.self)
        XCTAssertGreaterThan(all.count, 90)
        let missing = all.filter { !store.responds(to: $0) }.map(NSStringFromSelector)
        XCTAssertEqual(missing, [], "no owner for: \(missing)")
    }

    func testForwardedCallsWorkBeforeOpen() {
        // MXFileStore до загрузки отвечает пусто; новый стор не должен падать на «unrecognized selector».
        let store = makeStore()
        XCTAssertFalse(store.eventExists(withEventId: "$e", inRoom: "!r:x"))
        XCTAssertNil(store.event(withEventId: "$e", inRoom: "!r:x"))
        XCTAssertEqual(store.roomIds, [])
        XCTAssertNil(store.eventStreamToken)
        store.eventStreamToken = "s1"
        XCTAssertEqual(store.eventStreamToken, "s1")

        let page = store.latestPage(inRoom: "!r:x", thread: nil, limit: 50, types: nil)
        XCTAssertEqual(page.events.count, 0)
        XCTAssertEqual(store.holes(inRoom: "!r:x", thread: nil), [])
        XCTAssertEqual(
            store.countEvents(inRoom: "!r:x", afterEventId: nil, types: nil, excludingSender: nil, threadId: nil, limit: 10),
            UInt(NSNotFound)
        )
        XCTAssertEqual(store.historyContexts(forRoom: "!r:x"), [])
    }

    // MARK: - Open

    func testOpenCreatesEncryptedDatabaseAtAccountPath() throws {
        let store = makeStore()
        try open(store)

        let url = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(url.path.contains(userId), "the path must not reveal the MXID")
        XCTAssertEqual(url.lastPathComponent, "store.sqlite")

        let database = try XCTUnwrap(store.database)
        XCTAssertFalse(database.cipherVersion.isEmpty)
        XCTAssertEqual(database.readValue { $0.scalarInt("PRAGMA user_version") }, Int64(MXSQLiteSchema.currentVersion))
        XCTAssertNotNil(sandbox.keys.keys[MXSQLiteStore.keyIdentifier(forUserId: userId)])
        XCTAssertTrue(store.isPermanent)
        store.close()
    }

    #if DEBUG
    func testTemporaryProbeFailureKeepsFileKeyAndLocalDataUntilNextOpen() throws {
        let room = "!draft:test"
        let first = makeStore()
        try open(first)
        first.storePartialAttributedTextMessage(
            forRoom: room,
            partialAttributedTextMessage: NSAttributedString(string: "draft")
        )
        let outgoing = try pendingMessage(id: "kMXEventLocalId_pending", room: room)
        first.storeOutgoingMessage(forRoom: room, outgoingMessage: outgoing)
        first.flush()
        first.close()
        let url = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory)
        let bytes = try Data(contentsOf: url)
        let keyId = MXSQLiteStore.keyIdentifier(forUserId: userId)
        let key = try sandbox.keys.keyMaterial(forIdentifier: keyId, create: false)
        let metrics = MetricsRecorder()
        let second = MXSQLiteSessionStore(
            keyProvider: sandbox.keys,
            rootDirectory: sandbox.directory,
            readOnly: false
        )
        second.legacyFileStoreURL = sandbox.directory.appendingPathComponent("legacy")
        second.metricsDelegate = metrics
        MXSQLiteSessionStore.clearOpenFailure(forUserId: userId)
        var attempts = 0
        MXSQLiteDatabase.setProbeFailureForTesting { path in
            guard path == url else { return 0 }
            attempts += 1
            return 7 // SQLITE_NOMEM
        }
        defer {
            MXSQLiteDatabase.setProbeFailureForTesting(nil)
            MXSQLiteSessionStore.clearOpenFailure(forUserId: userId)
        }
        XCTAssertThrowsError(try open(second)) { error in
            XCTAssertEqual((error as NSError).code, MXSQLiteError.Code.transient.rawValue)
        }
        second.close()
        MXSQLiteDatabase.setProbeFailureForTesting(nil)
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(metrics.resets.isEmpty)
        XCTAssertFalse(MXSQLiteSessionStore.hasOpenFailure(forUserId: userId))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertTrue(try sandbox.keys.keyMaterial(forIdentifier: keyId, create: false).key == key.key)
        let reopened = makeStore()
        try open(reopened)
        defer { reopened.close() }
        XCTAssertEqual(reopened.partialAttributedTextMessage(ofRoom: room)?.string, "draft")
        XCTAssertEqual(reopened.outgoingMessages(inRoom: room)?.map(\.eventId), ["kMXEventLocalId_pending"])
    }

    func testSignOutRemovesOnlyThisAccountsTemporaryData() throws {
        let first = credentials()
        let other = MXCredentials(
            homeServer: "https://example.org",
            userId: "@other-\(UUID().uuidString):example.org",
            accessToken: "test"
        )
        defer {
            MXSQLiteSessionStore.clearAfterLogout(for: first)
            MXSQLiteSessionStore.clearAfterLogout(for: other)
        }
        let otherId = try XCTUnwrap(other.userId)
        for (account, id) in [(first, userId), (other, otherId)] {
            _ = MXSQLiteSessionStore.temporaryFileStore(for: account)
            let url = MXSQLiteLegacyImport.fileStoreURL(forUserId: id)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("draft".utf8).write(to: url.appendingPathComponent("sentinel"))
        }
        MXSQLiteSessionStore.clearAfterLogout(for: first)
        XCTAssertFalse(MXSQLiteSessionStore.hasTemporaryFileStore(forUserId: userId))
        XCTAssertTrue(MXSQLiteSessionStore.hasTemporaryFileStore(forUserId: otherId))
        let removed = MXSQLiteLegacyImport.fileStoreURL(forUserId: userId)
        XCTAssertFalse(FileManager.default.fileExists(atPath: removed.path))
        let untouched = MXSQLiteLegacyImport.fileStoreURL(forUserId: otherId).appendingPathComponent("sentinel")
        XCTAssertEqual(try Data(contentsOf: untouched), Data("draft".utf8))
    }

    func testVersionReadFailurePreservesSummariesAndAllowsRetry() throws {
        let first = makeStore()
        try open(first)
        let room = "!saved:example.org"
        let summary = try XCTUnwrap(MXRoomSummary(roomId: room, andMatrixSession: nil))
        summary.displayName = "Saved"
        first.roomSummaryStore.storeSummary(summary)
        first.flush()
        first.close()
        let url = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory)
        let canonicalPath = url.resolvingSymlinksInPath().path
        MXSQLiteDatabase.setVersionReadFailureForTesting { $0.resolvingSymlinksInPath().path == canonicalPath ? 7 : 0 }
        defer { MXSQLiteDatabase.setVersionReadFailureForTesting(nil) }
        let second = makeStore()
        XCTAssertThrowsError(try open(second)) { error in
            XCTAssertEqual((error as NSError).code, MXSQLiteError.Code.transient.rawValue)
        }
        second.close()
        MXSQLiteDatabase.setVersionReadFailureForTesting(nil)
        let reopened = makeStore()
        try open(reopened)
        defer { reopened.close() }
        XCTAssertEqual(reopened.roomSummaryStore.summary(ofRoom: room)?.displayName, "Saved")
    }

    func testFirstReaderRetriesItsOwnTransientProbe() throws {
        let url = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory)
        var calls = 0
        MXSQLiteDatabase.setProbeFailureForTesting { path in
            guard path == url else { return 0 }
            calls += 1
            return calls == 2 ? 7 : 0
        }
        defer { MXSQLiteDatabase.setProbeFailureForTesting(nil) }
        let store = makeStore()
        try open(store)
        defer { store.close() }
        XCTAssertGreaterThan(calls, 2)
    }

    func testTransientProbeSucceedsOnRetryWithoutResettingStore() throws {
        let first = makeStore()
        try open(first)
        first.close()
        let identifier = MXSQLiteStore.keyIdentifier(forUserId: userId)
        let key = try sandbox.keys.keyMaterial(forIdentifier: identifier, create: false)
        let url = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory)
        var attempts = 0
        MXSQLiteDatabase.setProbeFailureForTesting { path in
            guard path == url else { return 0 }
            attempts += 1
            return attempts == 1 ? 7 : 0
        }
        defer { MXSQLiteDatabase.setProbeFailureForTesting(nil) }
        let store = makeStore()
        let metrics = MetricsRecorder()
        store.metricsDelegate = metrics
        try open(store)
        defer { store.close() }
        XCTAssertGreaterThanOrEqual(attempts, 2)
        XCTAssertTrue(metrics.resets.isEmpty)
        XCTAssertTrue(try sandbox.keys.keyMaterial(forIdentifier: identifier, create: false).key == key.key)
    }
    #endif

    func testBackupExclusionCoversAccountAndSQLiteFiles() throws {
        let store = makeStore()
        try open(store)
        defer { store.close() }
        let url = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory)
        let files = ["", "-wal", "-shm"].map { URL(fileURLWithPath: url.path + $0) }
        for item in [url.deletingLastPathComponent()] + files {
            XCTAssertTrue(FileManager.default.fileExists(atPath: item.path))
            let values = try item.resourceValues(forKeys: [.isExcludedFromBackupKey])
            XCTAssertEqual(values.isExcludedFromBackup, true, item.lastPathComponent)
        }
    }

    #if DEBUG
    func testOnlyDefiniteDatabaseErrorsResetFilesAndKeys() throws {
        for code: Int32 in [11, 26, 10, 5] { // CORRUPT, NOTADB, IOERR, BUSY
            let first = makeStore()
            try open(first)
            first.close()
            let url = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory)
            let identifier = MXSQLiteStore.keyIdentifier(forUserId: userId)
            let material = try sandbox.keys.keyMaterial(forIdentifier: identifier, create: false)
            var remaining = 1
            MXSQLiteDatabase.setProbeFailureForTesting { path in
                guard path == url, remaining > 0 else { return 0 }
                remaining -= 1
                return code
            }
            defer { MXSQLiteDatabase.setProbeFailureForTesting(nil) }
            let second = makeStore()
            let metrics = MetricsRecorder()
            second.metricsDelegate = metrics
            let damaged = code == 11 || code == 26
            if damaged {
                try open(second)
                XCTAssertEqual(metrics.resets.count, 1)
            } else {
                XCTAssertThrowsError(try open(second))
                XCTAssertTrue(metrics.resets.isEmpty)
            }
            let newMaterial = try sandbox.keys.keyMaterial(forIdentifier: identifier, create: false)
            XCTAssertEqual(material.key != newMaterial.key, damaged)
            second.close()
        }
    }

    func testExtensionDoesNotResetStoreOnBrokenProbe() throws {
        let first = makeStore()
        try open(first)
        first.close()
        let url = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory)
        let bytes = try Data(contentsOf: url)
        let identifier = MXSQLiteStore.keyIdentifier(forUserId: userId)
        let key = try sandbox.keys.keyMaterial(forIdentifier: identifier, create: false)
        MXSQLiteDatabase.setProbeFailureForTesting { $0 == url ? 26 : 0 }
        defer { MXSQLiteDatabase.setProbeFailureForTesting(nil) }
        let reader = MXSQLiteStore(forExtensionWithKeyProvider: sandbox.keys, rootDirectory: sandbox.directory)
        XCTAssertThrowsError(try open(reader))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertTrue(try sandbox.keys.keyMaterial(forIdentifier: identifier, create: false).key == key.key)
    }
    #endif

    func testMissingKeyAndUnavailableCipherLeaveOldFileUntouched() throws {
        let first = makeStore()
        try open(first)
        first.close()
        let url = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory)
        let data = try Data(contentsOf: url)
        let identifier = MXSQLiteStore.keyIdentifier(forUserId: userId)
        sandbox.keys.removeKeyMaterial(forIdentifier: identifier)
        MXSQLiteDatabase.setCipherVersionQueryForTesting("SELECT ''")
        defer { MXSQLiteDatabase.setCipherVersionQueryForTesting(nil) }
        XCTAssertThrowsError(try open(makeStore())) { error in
            XCTAssertEqual((error as NSError).code, MXSQLiteError.Code.cipherUnavailable.rawValue)
        }
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertNil(sandbox.keys.keys[identifier])
    }

    #if DEBUG
    @MainActor
    func testSessionUsesFileStoreOnlyForCurrentRunThenReimportsNewDraft() throws {
        let options = MXSDKOptions.sharedInstance()
        let previous = options.enableCryptoWhenStartingMXSession
        options.enableCryptoWhenStartingMXSession = false
        let account = credentials()
        account.deviceId = "test"
        let legacy = MXSQLiteLegacyImport.fileStoreURL(forUserId: userId)
        let positionKey = MXSlidingSyncPersistenceKey(account)
        defer {
            MXSQLiteDatabase.setProbeFailureForTesting(nil)
            options.enableCryptoWhenStartingMXSession = previous
            MXSQLiteSessionStore.clearAfterLogout(for: account)
            UserDefaults.standard.removeObject(forKey: positionKey)
            try? FileManager.default.removeItem(at: legacy)
        }
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        func sessionStore() -> MXSQLiteSessionStore {
            MXSQLiteSessionStore(keyProvider: sandbox.keys, rootDirectory: sandbox.directory, readOnly: false)
        }
        let first = sessionStore()
        try open(first)
        XCTAssertTrue(first.legacyImportResult?.succeeded == true)
        let existingRoom = "!original:example.org"
        let summary = try XCTUnwrap(MXRoomSummary(roomId: existingRoom, andMatrixSession: nil))
        summary.displayName = "Original"
        let last = MXRoomLastMessage(event: try pendingMessage(id: "$last", room: existingRoom))
        last.text = "Cached"
        summary.updateLastMessage(last)
        first.roomSummaryStore.storeSummary(summary)
        first.setUnreadForRoom(existingRoom)
        let interrupted = try pendingMessage(id: "kMXEventLocalId_interrupted", room: existingRoom)
        interrupted.sentState = MXEventSentStateSending
        first.storeOutgoingMessage(forRoom: existingRoom, outgoingMessage: interrupted)
        first.store(MXMyUser(userId: userId, andDisplayname: "Owner", andAvatarUrl: nil))
        first.trscSlidingSyncState = ["position": "old-sqlite"]
        first.flush()
        XCTAssertEqual(first.roomSummaryStore.countOfRooms, 1)
        first.close()
        let url = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory)
        let keyId = MXSQLiteStore.keyIdentifier(forUserId: userId)
        let key = try sandbox.keys.keyMaterial(forIdentifier: keyId, create: false)
        UserDefaults.standard.set(["position": "old-sqlite"], forKey: positionKey)
        MXSQLiteDatabase.setProbeFailureForTesting { $0 == url ? 7 : 0 }
        let rest = MXRestClient(credentials: account, unrecognizedCertificateHandler: nil)
        let session = try XCTUnwrap(MXSession(matrixRestClient: rest))
        let ready = expectation(description: "Сессия на временном файловом хранилище")
        session.setStore(sessionStore()) { response in
            if case .failure(let error) = response { XCTFail("Ошибка запуска: \(error)") }
            ready.fulfill()
        }
        wait(for: [ready], timeout: 10)
        MXSQLiteDatabase.setProbeFailureForTesting(nil)
        XCTAssertEqual(session.state, .storeDataReady)
        let fallback = try XCTUnwrap(session.store as? MXFileStore)
        XCTAssertTrue(MXSQLiteSessionStore.hasTemporaryFileStore(forUserId: userId))
        XCTAssertNil(UserDefaults.standard.object(forKey: positionKey))
        XCTAssertFalse(MXSQLiteSessionStore.hasOpenFailure(forUserId: userId))
        let room = "!temporary:example.org"
        fallback.storePartialAttributedTextMessage(
            forRoom: room,
            partialAttributedTextMessage: NSAttributedString(string: "new draft")
        )
        let pending = try pendingMessage(id: "kMXEventLocalId_temporary", room: room)
        let sent = try pendingMessage(id: "$sent", room: room)
        fallback.storeOutgoingMessage(forRoom: room, outgoingMessage: sent)
        fallback.storeOutgoingMessage(forRoom: room, outgoingMessage: pending)
        fallback.eventStreamToken = "test"
        let saved = expectation(description: "Черновик сохранён")
        fallback.commit { saved.fulfill() }
        wait(for: [saved], timeout: 10)
        session.close()

        // Новый отказ на следующем запуске не должен лишить пользователя его временной сессии.
        MXSQLiteDatabase.setProbeFailureForTesting { $0 == url ? 5 : 0 }
        let busy = try XCTUnwrap(MXSession(matrixRestClient: MXRestClient(
            credentials: account,
            unrecognizedCertificateHandler: nil
        )))
        let busyReady = expectation(description: "После SQLITE_BUSY доступен файловый стор")
        busy.setStore(sessionStore()) { response in
            if case .failure(let error) = response { XCTFail("Ошибка повторного запуска: \(error)") }
            busyReady.fulfill()
        }
        wait(for: [busyReady], timeout: 10)
        MXSQLiteDatabase.setProbeFailureForTesting(nil)
        XCTAssertTrue(busy.store is MXFileStore)
        XCTAssertTrue(MXSQLiteSessionStore.hasOpenFailure(forUserId: userId))
        busy.close()
        MXSQLiteSessionStore.clearOpenFailure(forUserId: userId)
        XCTAssertTrue(MXSQLiteSessionStore.hasTemporaryFileStore(forUserId: userId))
        let next = sessionStore()
        let nextRest = MXRestClient(credentials: account, unrecognizedCertificateHandler: nil)
        let recovered = try XCTUnwrap(MXSession(matrixRestClient: nextRest))
        let mounted = expectation(description: "Сводки доступны до первого сетевого запроса")
        recovered.setStore(next) { response in
            if case .failure(let error) = response { XCTFail("Ошибка восстановления: \(error)") }
            mounted.fulfill()
        }
        wait(for: [mounted], timeout: 10)
        XCTAssertEqual(recovered.myUser.displayname, "Owner")
        XCTAssertEqual(next.trscSlidingSyncState?["position"] as? String, "old-sqlite")
        XCTAssertEqual(next.roomSummaryStore.summary(ofRoom: existingRoom)?.displayName, "Original")
        XCTAssertNotNil(recovered.room(withRoomId: existingRoom))
        XCTAssertNotNil(recovered.room(withRoomId: room))
        let refreshed = expectation(description: "Серверное сообщение удалено из очереди")
        DispatchQueue.main.async { refreshed.fulfill() }
        wait(for: [refreshed], timeout: 2)
        XCTAssertFalse(MXSQLiteSessionStore.hasTemporaryFileStore(forUserId: userId))
        XCTAssertTrue(try sandbox.keys.keyMaterial(forIdentifier: keyId, create: false).key == key.key)
        XCTAssertEqual(next.partialAttributedTextMessage(ofRoom: room)?.string, "new draft")
        XCTAssertEqual(next.outgoingMessages(inRoom: room)?.map(\.eventId), ["kMXEventLocalId_temporary"])
        XCTAssertTrue(next.isRoomMarked(asUnread: existingRoom))
        XCTAssertEqual(next.roomSummaryStore.summary(ofRoom: existingRoom)?.lastMessage?.text, "Cached")
        XCTAssertEqual(next.outgoingMessages(inRoom: existingRoom)?.first?.sentState, MXEventSentStateFailed)
        next.flush()
        recovered.close()
        let final = sessionStore()
        try open(final)
        defer { final.close() }
        XCTAssertEqual(final.roomSummaryStore.summary(ofRoom: existingRoom)?.displayName, "Original")
        XCTAssertTrue(final.isRoomMarked(asUnread: existingRoom))
        XCTAssertEqual(final.roomSummaryStore.summary(ofRoom: existingRoom)?.lastMessage?.text, "Cached")
        XCTAssertEqual(final.outgoingMessages(inRoom: existingRoom)?.first?.sentState, MXEventSentStateFailed)
        XCTAssertEqual(final.outgoingMessages(inRoom: room)?.map(\.eventId), ["kMXEventLocalId_temporary"])
    }
    #endif

    #if DEBUG
    func testOpenFailureMetricDistinguishesTemporaryErrorAndCipherRefusal() throws {
        let sink = OpenFailureSink()
        let previous = MXTrscStoreMetrics.sink
        MXTrscStoreMetrics.sink = sink
        defer {
            MXSQLiteDatabase.setProbeFailureForTesting(nil)
            MXSQLiteDatabase.setCipherVersionQueryForTesting(nil)
            MXTrscStoreMetrics.sink = previous
        }
        let store = makeStore()
        store.metricsDelegate = MXTrscStoreMetrics.shared
        let url = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory)
        MXSQLiteDatabase.setProbeFailureForTesting { $0 == url ? 7 : 0 }
        XCTAssertThrowsError(try open(store))
        MXSQLiteDatabase.setProbeFailureForTesting(nil)
        MXSQLiteDatabase.setCipherVersionQueryForTesting("SELECT ''")
        XCTAssertThrowsError(try open(store))
        MXSQLiteDatabase.setCipherVersionQueryForTesting(nil)
        MXSQLiteDatabase.setProbeFailureForTesting { path in
            guard path == url else { return 0 }
            MXSQLiteDatabase.setProbeFailureForTesting(nil)
            return 26
        }
        try open(store)
        store.close()
        XCTAssertEqual(sink.names, ["store_open_failed", "store_open_failed", "store_reset"])
        XCTAssertTrue(sink.details.first?.contains("reason=transient") == true)
        XCTAssertTrue(sink.details.last == "key_rejected")
        XCTAssertFalse(sink.details.joined().contains(userId))
    }
    #endif

    func testLostKeyRecreatesTheStore() throws {
        let first = makeStore()
        try open(first)
        try first.database?.write { connection in
            try connection.run("INSERT INTO meta (key, value) VALUES ('event_stream_token', 's9')", bind: nil)
        }
        first.close()

        // Восстановление на другое устройство: ключ ThisDeviceOnly не переехал, файл есть.
        sandbox.keys.removeKeyMaterial(forIdentifier: MXSQLiteStore.keyIdentifier(forUserId: userId))

        let metrics = MetricsRecorder()
        let second = makeStore()
        second.metricsDelegate = metrics
        try open(second)
        XCTAssertEqual(metrics.resets, ["key_rejected"])
        XCTAssertEqual(second.database?.readValue { $0.scalarInt("SELECT count(*) FROM meta") }, 0)
        XCTAssertEqual(metrics.opens, 1)
        second.close()
    }

    func testOpenFailsClosedWithoutCipherAndKeepsTheFile() throws {
        let first = makeStore()
        try open(first)
        first.close()
        let url = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory)
        let before = try XCTUnwrap(FileManager.default.contents(atPath: url.path))

        MXSQLiteDatabase.setCipherVersionQueryForTesting("SELECT ''")
        defer { MXSQLiteDatabase.setCipherVersionQueryForTesting(nil) }

        let second = makeStore()
        XCTAssertThrowsError(try open(second)) { error in
            XCTAssertEqual((error as NSError).code, MXSQLiteError.Code.cipherUnavailable.rawValue)
        }
        XCTAssertNil(second.database)
        XCTAssertEqual(FileManager.default.contents(atPath: url.path), before, "fail-closed must not wipe the store")
    }

    func testReadOnlyStoreNeedsAnExistingFile() throws {
        let readOnly = makeStore(readOnly: true)
        XCTAssertThrowsError(try open(readOnly))

        let writer = makeStore()
        try open(writer)
        writer.close()

        let nse = makeStore(readOnly: true)
        try open(nse)
        XCTAssertEqual(nse.database?.readOnly, true)
        nse.close()
    }

    // MARK: - Commit and deletion

    func testCommitWithNothingPendingCompletes() throws {
        let store = makeStore()
        try open(store)
        let done = expectation(description: "commit")
        store.commit { done.fulfill() }
        wait(for: [done], timeout: 5)
        store.close()
    }

    func testDeleteRoomRemovesItsRowsOnCommit() throws {
        let store = makeStore()
        try open(store)
        let database = try XCTUnwrap(store.database)
        try database.write { connection in
            try connection.run("INSERT INTO room (rid, room_id) VALUES (3, '!gone:x'), (4, '!kept:x')", bind: nil)
            try connection.run(
                "INSERT INTO event (rid, ord, event_id, type, ts, json) VALUES (3, 1, '$a', 't', 1, x'00'), (4, 1, '$b', 't', 1, x'00')",
                bind: nil
            )
            try connection.run("INSERT INTO hole (rid, lo, hi) VALUES (3, 0, 1)", bind: nil)
        }

        store.deleteRoom("!gone:x")
        let done = expectation(description: "commit")
        store.commit { done.fulfill() }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(database.readValue { $0.scalarText("SELECT group_concat(room_id) FROM room") }, "!kept:x")
        XCTAssertEqual(database.readValue { $0.scalarText("SELECT group_concat(event_id) FROM event") }, "$b")
        XCTAssertEqual(database.readValue { $0.scalarInt("SELECT count(*) FROM hole") }, 0)
        store.close()
    }

    func testDeleteAllDataRemovesFileAndKey() throws {
        let store = makeStore()
        try open(store)
        let url = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        store.deleteAllData()

        XCTAssertNil(store.database)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + "-wal"))
        XCTAssertNil(sandbox.keys.keys[MXSQLiteStore.keyIdentifier(forUserId: userId)])

        // Как MXFileStore после clearCache: тот же объект открывается заново пустым.
        try open(store)
        XCTAssertNotNil(store.database)
        store.close()
    }
}

private final class MetricsRecorder: NSObject, MXStoreMetricsDelegate {
    private let lock = NSLock()
    private var _resets: [String] = []
    private var _opens = 0

    var resets: [String] { lock.lock(); defer { lock.unlock() }; return _resets }
    var opens: Int { lock.lock(); defer { lock.unlock() }; return _opens }

    func store(_ store: MXStore, didResetWithReason reason: String) {
        lock.lock(); _resets.append(reason); lock.unlock()
    }

    func store(_ store: MXStore, didOpenInMilliseconds milliseconds: Double, databaseBytes bytes: UInt64) {
        lock.lock(); _opens += 1; lock.unlock()
    }
}

private final class OpenFailureSink: NSObject, MXTrscStoreMetricsSink {
    private let lock = NSLock()
    private var marks: [(String, String)] = []

    var names: [String] {
        lock.lock()
        defer { lock.unlock() }
        return marks.map(\.0)
    }

    var details: [String] {
        lock.lock()
        defer { lock.unlock() }
        return marks.map(\.1)
    }

    func storeMetricsEvent(_ name: String, milliseconds: Double, detail: String) {
        lock.lock()
        marks.append((name, detail))
        lock.unlock()
    }

    func storeMetricsContext(_ key: String, value: Any) {}
}
