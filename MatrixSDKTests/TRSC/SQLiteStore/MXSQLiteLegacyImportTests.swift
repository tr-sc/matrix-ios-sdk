//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import MatrixSDK
import XCTest

private final class InvalidOutgoingMessagesArchive: MXFileRoomOutgoingMessagesStore {
    override func encode(with coder: NSCoder) {
        coder.encode(NSNumber(value: 42), forKey: "outgoingMessages")
    }

    override var classForKeyedArchiver: AnyClass? { MXFileRoomOutgoingMessagesStore.self }
}

/// Перенос черновиков и неотправленных из папки MXFileStore в новую базу при переключении (решение владельца).
final class MXSQLiteLegacyImportTests: XCTestCase {
    private var harness: MXSQLiteStoreHarness!
    private var legacy: URL!
    private let roomA = "!a:example.org"
    private let roomB = "!b:example.org"

    override func setUpWithError() throws {
        try super.setUpWithError()
        harness = try MXSQLiteStoreHarness(self, name: name)
        legacy = harness.sandbox.directory.appendingPathComponent("MXFileStore/@harness:example.org", isDirectory: true)
    }

    override func tearDown() {
        harness.remove()
        super.tearDown()
    }

    private func roomFolder(_ roomId: String) throws -> URL {
        let url = legacy.appendingPathComponent("rooms/\(roomId)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Архивы в формате MXFileStore: `outgoingMessages` и `messages` (MXFileRoomStore с историей и черновиком).
    private func writeLegacyRoom(_ roomId: String, outgoing: [MXEvent], draft: String?, history: Int = 50) throws {
        let folder = try roomFolder(roomId)
        if !outgoing.isEmpty {
            let store = MXFileRoomOutgoingMessagesStore()
            outgoing.forEach { store.storeOutgoingMessage($0) }
            try NSKeyedArchiver.archivedData(withRootObject: store, requiringSecureCoding: false)
                .write(to: folder.appendingPathComponent("outgoingMessages"))
        }
        let roomStore = MXFileRoomStore()
        for index in 0..<history {
            roomStore.store(MXSQLiteStoreHarness.message(eventId: "$h\(index)", roomId: roomId), direction: .forwards)
        }
        if let draft {
            roomStore.partialAttributedTextMessage = NSAttributedString(string: draft)
        }
        try NSKeyedArchiver.archivedData(withRootObject: roomStore, requiringSecureCoding: false)
            .write(to: folder.appendingPathComponent("messages"))
    }

    private func echo(_ localId: String, roomId: String) -> MXEvent {
        let event = MXSQLiteStoreHarness.message(eventId: localId, roomId: roomId, body: localId)
        event.sentState = MXEventSentStateFailed
        return event
    }

    func testImportsOutgoingAndDraftsButNotHistory() throws {
        try writeLegacyRoom(roomA, outgoing: [echo("~a1", roomId: roomA), echo("~a2", roomId: roomA)], draft: "draft A")
        try writeLegacyRoom(roomB, outgoing: [], draft: "draft B")
        try writeLegacyRoom("!empty:example.org", outgoing: [], draft: nil)

        harness.store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "old draft"))
        harness.commit()
        XCTAssertEqual(harness.store.partialAttributedTextMessage(ofRoom: roomA)?.string, "old draft")
        XCTAssertNil(harness.store.partialAttributedTextMessage(ofRoom: roomB))

        let result = MXSQLiteLegacyImport.importFromFileStore(at: legacy, into: harness.store)
        XCTAssertFalse(result.skipped)
        XCTAssertEqual(result.outgoingCount, 2)
        XCTAssertEqual(result.draftCount, 2)
        XCTAssertEqual(result.roomCount, 2)
        XCTAssertEqual(harness.store.partialAttributedTextMessage(ofRoom: roomA)?.string, "draft A")
        XCTAssertEqual(harness.store.partialAttributedTextMessage(ofRoom: roomB)?.string, "draft B")

        // Импорт сразу на диске: переоткрытие без commit.
        let reopened = try harness.reopen()
        XCTAssertEqual(reopened.outgoingMessages(inRoom: roomA)?.compactMap(\.eventId), ["~a1", "~a2"])
        XCTAssertEqual(reopened.outgoingMessages(inRoom: roomA)?.first?.sentState, MXEventSentStateFailed)
        XCTAssertEqual(reopened.partialAttributedTextMessage(ofRoom: roomA)?.string, "draft A")
        XCTAssertEqual(reopened.partialAttributedTextMessage(ofRoom: roomB)?.string, "draft B")
        XCTAssertEqual(harness.count("SELECT COUNT(*) FROM event"), 0, "history is not imported")
    }

    func testImportRunsOnce() throws {
        try writeLegacyRoom(roomA, outgoing: [echo("~a1", roomId: roomA)], draft: "first")
        XCTAssertFalse(MXSQLiteLegacyImport.importFromFileStore(at: legacy, into: harness.store).skipped)

        // Пользователь уже поменял черновик в новой базе; папка MXFileStore не удалилась.
        harness.store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "newer"))
        harness.store.removeAllOutgoingMessages(fromRoom: roomA)
        harness.commit()

        let reopened = try harness.reopen()
        XCTAssertTrue(MXSQLiteLegacyImport.importFromFileStore(at: legacy, into: reopened).skipped)
        XCTAssertEqual(reopened.partialAttributedTextMessage(ofRoom: roomA)?.string, "newer")
        XCTAssertEqual(reopened.outgoingMessages(inRoom: roomA)?.count, 0)
    }

    func testMissingFolderImportsNothingAndIsMarkedDone() throws {
        let result = MXSQLiteLegacyImport.importFromFileStore(at: legacy, into: harness.store)
        XCTAssertFalse(result.skipped)
        XCTAssertEqual(result.outgoingCount + result.draftCount, 0)
        XCTAssertEqual(harness.count("SELECT COUNT(*) FROM meta WHERE key = 'legacy_import_done'"), 1)
    }

    func testCorruptArchivesFailImportAndPreserveSourceForRetry() throws {
        let folder = try roomFolder(roomA)
        try Data("not an archive".utf8).write(to: folder.appendingPathComponent("outgoingMessages"))
        try Data("not an archive".utf8).write(to: folder.appendingPathComponent("messages"))
        try writeLegacyRoom(roomB, outgoing: [echo("~b1", roomId: roomB)], draft: nil)

        let result = MXSQLiteLegacyImport.importFromFileStore(at: legacy, into: harness.store)
        XCTAssertFalse(result.succeeded)
        XCTAssertNotNil(result.error)
        XCTAssertEqual(harness.count("SELECT COUNT(*) FROM meta WHERE key = 'legacy_import_done'"), 0)
        XCTAssertEqual(harness.count("SELECT COUNT(*) FROM outgoing"), 0, "failed import must not durably commit any room's outgoing data")

        try FileManager.default.removeItem(at: folder)
        let retried = MXSQLiteLegacyImport.importFromFileStore(at: legacy, into: harness.store)
        XCTAssertTrue(retried.succeeded)
        XCTAssertEqual(harness.store.outgoingMessages(inRoom: roomB)?.count, 1)
    }

    func testRoomDirectoryEnumerationFailureDoesNotMarkImportComplete() throws {
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("not a directory".utf8).write(to: legacy.appendingPathComponent("rooms"))

        let result = MXSQLiteLegacyImport.importFromFileStore(at: legacy, into: harness.store)
        XCTAssertFalse(result.succeeded)
        XCTAssertNotNil(result.error)
        XCTAssertEqual(harness.count("SELECT COUNT(*) FROM meta WHERE key = 'legacy_import_done'"), 0)
    }

    func testFailedImportTransactionCanRetryAfterReopen() throws {
        try writeLegacyRoom(roomA, outgoing: [echo("~retry", roomId: roomA)], draft: "retry draft")
        try harness.database.exec("CREATE TRIGGER reject_outgoing BEFORE INSERT ON outgoing BEGIN SELECT RAISE(ABORT, 'test failure'); END")

        let failed = MXSQLiteLegacyImport.importFromFileStore(at: legacy, into: harness.store)
        XCTAssertFalse(failed.succeeded)
        XCTAssertNotNil(failed.error)
        XCTAssertEqual(harness.count("SELECT COUNT(*) FROM meta WHERE key = 'legacy_import_done'"), 0)
        XCTAssertEqual(harness.store.outgoingMessages(inRoom: roomA)?.count, 0)
        XCTAssertNil(harness.store.partialAttributedTextMessage(ofRoom: roomA))

        try harness.database.exec("DROP TRIGGER reject_outgoing")
        try harness.reopen()
        let retried = MXSQLiteLegacyImport.importFromFileStore(at: legacy, into: harness.store)
        XCTAssertTrue(retried.succeeded)
        XCTAssertFalse(retried.skipped)
        XCTAssertEqual(harness.count("SELECT COUNT(*) FROM meta WHERE key = 'legacy_import_done'"), 1)
        XCTAssertEqual(harness.count("SELECT COUNT(*) FROM outgoing"), 1)
        let reopened = try harness.reopen()
        XCTAssertEqual(reopened.outgoingMessages(inRoom: roomA)?.compactMap(\.eventId), ["~retry"])
        XCTAssertEqual(reopened.partialAttributedTextMessage(ofRoom: roomA)?.string, "retry draft")
    }

    func testReadOnlyStoreRejectsImportEvenWithCommittedMarker() throws {
        XCTAssertTrue(MXSQLiteLegacyImport.importFromFileStore(at: legacy, into: harness.store).succeeded)
        let reader = MXSQLiteStore(keyProvider: harness.sandbox.keys, rootDirectory: harness.sandbox.directory, readOnly: true)
        try harness.open(reader)
        defer { reader.close() }

        let result = MXSQLiteLegacyImport.importFromFileStore(at: legacy, into: reader)
        XCTAssertTrue(result.skipped)
        XCTAssertFalse(result.succeeded)
        XCTAssertNotNil(result.error)
    }

    func testRollbackExportPreservesDraftAndOutgoingForFileStoreImport() throws {
        harness.store.storeOutgoingMessage(forRoom: roomA, outgoingMessage: echo("~rollback", roomId: roomA))
        harness.store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "rollback draft"))
        harness.commit()

        XCTAssertNoThrow(try MXSQLiteLegacyImport.exportLocalOnlyData(from: harness.store, toFileStoreAt: legacy, credentials: harness.credentials))

        let destination = try MXSQLiteStoreHarness(self, name: "\(name)-rollback-destination")
        defer { destination.remove() }
        let imported = MXSQLiteLegacyImport.importFromFileStore(at: legacy, into: destination.store)
        XCTAssertTrue(imported.succeeded)
        XCTAssertEqual(destination.store.outgoingMessages(inRoom: roomA)?.compactMap(\.eventId), ["~rollback"])
        XCTAssertEqual(destination.store.partialAttributedTextMessage(ofRoom: roomA)?.string, "rollback draft")
    }

    func testRollbackExportReportsSQLiteQueryFailureBeforeWritingFiles() throws {
        try harness.database.exec("ALTER TABLE outgoing RENAME TO unavailable_outgoing")

        XCTAssertThrowsError(try MXSQLiteLegacyImport.exportLocalOnlyData(from: harness.store, toFileStoreAt: legacy,
                                                                         credentials: harness.credentials)) { error in
            XCTAssertEqual((error as NSError).code, MXSQLiteError.Code.rollbackRead.rawValue)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testRollbackReconcilesClearedLocalDataWhenLegacyFolderSurvives() throws {
        try writeLegacyRoom(roomA, outgoing: [echo("~stale", roomId: roomA)], draft: "old draft")
        let imported = MXSQLiteLegacyImport.importFromFileStore(at: legacy, into: harness.store)
        XCTAssertTrue(imported.succeeded)

        harness.store.removeAllOutgoingMessages(fromRoom: roomA)
        harness.store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString())
        harness.commit()

        XCTAssertNoThrow(try MXSQLiteLegacyImport.exportLocalOnlyData(from: harness.store, toFileStoreAt: legacy, credentials: harness.credentials))

        let messagesURL = legacy.appendingPathComponent("rooms/\(roomA)/messages")
        let roomStore = try XCTUnwrap(NSKeyedUnarchiver.unarchiveObject(withFile: messagesURL.path) as? MXFileRoomStore)
        XCTAssertNil(roomStore.partialAttributedTextMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("rooms/\(roomA)/outgoingMessages").path))

        let destination = try MXSQLiteStoreHarness(self, name: "\(name)-stale-destination")
        defer { destination.remove() }
        XCTAssertTrue(MXSQLiteLegacyImport.importFromFileStore(at: legacy, into: destination.store).succeeded)
        XCTAssertEqual(destination.store.outgoingMessages(inRoom: roomA)?.count, 0)
        XCTAssertNil(destination.store.partialAttributedTextMessage(ofRoom: roomA))
    }

    func testRollbackExportFailsClosedForUnreadableExistingRoomArchive() throws {
        harness.store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "keep in SQLite"))
        let folder = try roomFolder(roomA)
        let messagesURL = folder.appendingPathComponent("messages")
        let corruptArchive = Data("not an archive".utf8)
        try corruptArchive.write(to: messagesURL)

        XCTAssertThrowsError(try MXSQLiteLegacyImport.exportLocalOnlyData(from: harness.store, toFileStoreAt: legacy, credentials: harness.credentials))
        XCTAssertEqual(try Data(contentsOf: messagesURL), corruptArchive, "rollback must not overwrite an archive it could not decode")
        XCTAssertEqual(harness.store.partialAttributedTextMessage(ofRoom: roomA)?.string, "keep in SQLite")
    }

    func testRollbackExportRejectsNonArrayOutgoingMessages() throws {
        let archive = try NSKeyedArchiver.archivedData(withRootObject: InvalidOutgoingMessagesArchive(), requiringSecureCoding: false)
        let archiveURL = try roomFolder(roomA).appendingPathComponent("outgoingMessages")
        try archive.write(to: archiveURL)

        XCTAssertThrowsError(try MXSQLiteLegacyImport.exportLocalOnlyData(from: harness.store, toFileStoreAt: legacy,
                                                                          credentials: harness.credentials)) { error in
            XCTAssertEqual((error as NSError).domain, "MXFileStoreLocalDataError")
            XCTAssertEqual(error.localizedDescription, "Invalid message collection in MXFileStore outgoing archive")
        }
        XCTAssertEqual(try Data(contentsOf: archiveURL), archive)
    }

    func testRollbackRefusesUnfinishedLegacyBackupWithoutDeletingEitherCopy() throws {
        let backup = legacy.appendingPathComponent("backup/sync-token", isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        harness.store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "keep both copies"))

        XCTAssertThrowsError(try MXSQLiteLegacyImport.exportLocalOnlyData(from: harness.store, toFileStoreAt: legacy, credentials: harness.credentials))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(harness.store.partialAttributedTextMessage(ofRoom: roomA)?.string, "keep both copies")
    }

    func testRollbackClearsSQLitePositionAndKeepsLocalDataAcrossSlidingSyncReset() throws {
        let userId = "@rollback-\(UUID().uuidString):example.org"
        let credentials = MXCredentials(homeServer: "https://example.org", userId: userId, accessToken: "token")
        let positionKey = MXSlidingSyncPersistenceKey(credentials)
        defer { UserDefaults.standard.removeObject(forKey: positionKey) }
        let fileStoreURL = MXSQLiteLegacyImport.fileStoreURL(forUserId: userId)
        try? FileManager.default.removeItem(at: fileStoreURL)
        defer { try? FileManager.default.removeItem(at: fileStoreURL) }

        let sandbox = MXSQLiteTestSandbox(name)
        defer { sandbox.remove() }
        let sqlite = MXSQLiteStore(keyProvider: sandbox.keys, rootDirectory: sandbox.directory, readOnly: false)
        try sqlite.openSynchronously(with: credentials)
        sqlite.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "survives startup"))
        sqlite.storeOutgoingMessage(forRoom: roomB, outgoingMessage: echo("~rollback", roomId: roomB))
        sqlite.close()
        UserDefaults.standard.set(["position": "sqlite-pos", "toDevicePosition": "sqlite-device-pos"], forKey: positionKey)
        XCTAssertNoThrow(try MXSQLiteSessionStore.deactivate(for: credentials, rootDirectory: sandbox.directory,
                                                             keyProvider: sandbox.keys, legacyFileStoreURL: fileStoreURL))
        XCTAssertNil(UserDefaults.standard.object(forKey: positionKey))

        let draftFile = fileStoreURL.appendingPathComponent("rooms/\(roomA)/messages")
        let outgoingRoomMessages = fileStoreURL.appendingPathComponent("rooms/\(roomB)/messages")
        XCTAssertTrue(FileManager.default.fileExists(atPath: draftFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outgoingRoomMessages.path))
        XCTAssertNotNil(NSKeyedUnarchiver.unarchiveObject(withFile: fileStoreURL.appendingPathComponent("MXFileStore").path))

        MXFileStore.setPreloadOptions([.roomMessages, .roomAccountData])
        defer { MXFileStore.setPreloadOptions(.roomAccountData) }
        func openFileStore() -> MXFileStore {
            let store = MXFileStore(credentials: credentials)
            let open = expectation(description: "MXFileStore opens")
            store.open(with: credentials, onComplete: { open.fulfill() }, failure: { error in
                XCTFail("MXFileStore open failed: \(error)")
                open.fulfill()
            })
            wait(for: [open], timeout: 10)
            return store
        }

        let fileStore = openFileStore()
        XCTAssertNil(fileStore.eventStreamToken)
        XCTAssertEqual(fileStore.partialAttributedTextMessage(ofRoom: roomA)?.string, "survives startup")
        XCTAssertEqual(fileStore.outgoingMessages(inRoom: roomB)?.compactMap(\.eventId), ["~rollback"])
        let cachedEvent = MXSQLiteStoreHarness.message(eventId: "$cached", roomId: roomA)
        fileStore.storeEvent(forRoom: roomA, event: cachedEvent, direction: .forwards)
        fileStore.storePaginationToken(ofRoom: roomA, andToken: "cached-pagination")
        fileStore.userAccountData = ["m.test": ["cached": true]]
        fileStore.syncFilterId = "cached-filter"
        fileStore.commit()
        fileStore.close()
        UserDefaults.standard.set(["position": "file-store-pos"], forKey: positionKey)

        // Старый экспорт мог не записать messages для комнаты с исходящими.
        try FileManager.default.removeItem(at: outgoingRoomMessages)
        let checkpointed = openFileStore()
        XCTAssertNotNil(checkpointed.event(withEventId: "$cached", inRoom: roomA))
        XCTAssertEqual(checkpointed.outgoingMessages(inRoom: roomB)?.compactMap(\.eventId), ["~rollback"])
        XCTAssertNotNil(checkpointed.userAccountData)
        XCTAssertEqual(checkpointed.syncFilterId, "cached-filter")
        checkpointed.close()

        // M_UNKNOWN_POS сбрасывает позицию до ответа на повторный запрос.
        let metadataURL = fileStoreURL.appendingPathComponent("MXFileStore")
        let previousMetadataURL = fileStoreURL.appendingPathComponent("previous-metadata")
        let previousMetadata = try Data(contentsOf: metadataURL)
        try FileManager.default.linkItem(at: metadataURL, to: previousMetadataURL)
        UserDefaults.standard.removeObject(forKey: positionKey)
        let reopened = openFileStore()
        XCTAssertEqual(try Data(contentsOf: previousMetadataURL), previousMetadata)
        XCTAssertNotEqual(try Data(contentsOf: metadataURL), previousMetadata)
        XCTAssertNil(reopened.event(withEventId: "$cached", inRoom: roomA))
        XCTAssertNil(reopened.paginationToken(ofRoom: roomA))
        XCTAssertNil(reopened.userAccountData)
        XCTAssertNil(reopened.syncFilterId)
        XCTAssertEqual(reopened.partialAttributedTextMessage(ofRoom: roomA)?.string, "survives startup")
        XCTAssertEqual(reopened.outgoingMessages(inRoom: roomB)?.compactMap(\.eventId), ["~rollback"])
        reopened.close()

        let restarted = openFileStore()
        XCTAssertEqual(restarted.partialAttributedTextMessage(ofRoom: roomA)?.string, "survives startup")
        XCTAssertEqual(restarted.outgoingMessages(inRoom: roomB)?.compactMap(\.eventId), ["~rollback"])
        restarted.close()

        let invalidDraftArchive = Data("corrupt room archive".utf8)
        let invalidOutgoingArchive = Data("corrupt outgoing archive".utf8)
        try invalidDraftArchive.write(to: outgoingRoomMessages)
        let draftRoomOutgoing = fileStoreURL.appendingPathComponent("rooms/\(roomA)/outgoingMessages")
        try invalidOutgoingArchive.write(to: draftRoomOutgoing)
        XCTAssertFalse(MXSQLiteLegacyImport.importFromFileStore(at: fileStoreURL, into: harness.store).succeeded)

        let recovered = openFileStore()
        XCTAssertEqual(recovered.partialAttributedTextMessage(ofRoom: roomA)?.string, "survives startup")
        XCTAssertEqual(recovered.outgoingMessages(inRoom: roomB)?.compactMap(\.eventId), ["~rollback"])
        recovered.close()
        let manager = FileManager.default
        let quarantine = fileStoreURL.appendingPathComponent("corruptArchives", isDirectory: true)
        for (roomId, archive) in [(roomA, invalidOutgoingArchive), (roomB, invalidDraftArchive)] {
            let folder = quarantine.appendingPathComponent(roomId, isDirectory: true)
            let isolated = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            XCTAssertEqual(isolated.count, 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(isolated.first)), archive)
        }

        XCTAssertEqual(try fileStoreURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertFalse(MXSQLiteStore.hasDatabase(forUserId: userId, rootDirectory: sandbox.directory))
    }

    func testDefaultFolderIsTheFileStoreLayout() {
        let url = MXSQLiteLegacyImport.fileStoreURL(forUserId: "@me:example.org")
        XCTAssertEqual(url.lastPathComponent, "@me:example.org")
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "MXFileStore")
    }

    func testOpeningWithPositionIsolatesCorruptArchivesWithAndWithoutPreload() throws {
        let userId = "@rollback-\(UUID().uuidString):example.org"
        let credentials = MXCredentials(homeServer: "https://example.org", userId: userId, accessToken: "token")
        let positionKey = MXSlidingSyncPersistenceKey(credentials)
        let fileStoreURL = MXSQLiteLegacyImport.fileStoreURL(forUserId: userId)
        defer {
            UserDefaults.standard.removeObject(forKey: positionKey)
            try? FileManager.default.removeItem(at: fileStoreURL)
            MXFileStore.setPreloadOptions(.roomAccountData)
        }

        let damagedRoom = "!damaged:example.org"
        harness.store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "keep"))
        harness.store.storeOutgoingMessage(forRoom: roomA, outgoingMessage: echo("~keep", roomId: roomA))
        harness.commit()
        try MXSQLiteLegacyImport.exportLocalOnlyData(from: harness.store, toFileStoreAt: fileStoreURL, credentials: credentials)
        UserDefaults.standard.set(["position": "saved-pos"], forKey: positionKey)

        let manager = FileManager.default
        let roomURL = fileStoreURL.appendingPathComponent("rooms/\(damagedRoom)", isDirectory: true)
        try manager.createDirectory(at: roomURL, withIntermediateDirectories: false)
        let messagesURL = roomURL.appendingPathComponent("messages")
        let outgoingURL = roomURL.appendingPathComponent("outgoingMessages")
        let quarantineURL = fileStoreURL.appendingPathComponent("corruptArchives/\(damagedRoom)", isDirectory: true)
        let badMessages = Data("invalid messages archive".utf8)
        let badOutgoing = try NSKeyedArchiver.archivedData(withRootObject: InvalidOutgoingMessagesArchive(), requiringSecureCoding: false)

        for preload in [false, true] {
            MXFileStore.setPreloadOptions(preload ? [.roomMessages, .roomAccountData] : .roomAccountData)
            try badMessages.write(to: messagesURL)
            try badOutgoing.write(to: outgoingURL)

            let store = MXFileStore(credentials: credentials)
            let opened = expectation(description: "open with saved sync position")
            store.open(with: credentials, onComplete: { opened.fulfill() }, failure: { error in
                XCTFail("Store failed to open: \(String(describing: error))")
                opened.fulfill()
            })
            wait(for: [opened], timeout: 10)
            XCTAssertEqual(manager.fileExists(atPath: messagesURL.path), !preload)
            XCTAssertNil(store.partialAttributedTextMessage(ofRoom: damagedRoom))
            XCTAssertTrue(store.outgoingMessages(inRoom: damagedRoom)?.isEmpty == true)
            XCTAssertFalse(manager.fileExists(atPath: messagesURL.path))
            XCTAssertFalse(manager.fileExists(atPath: outgoingURL.path))
            XCTAssertEqual(store.partialAttributedTextMessage(ofRoom: roomA)?.string, "keep")
            XCTAssertEqual(store.outgoingMessages(inRoom: roomA)?.compactMap(\.eventId), ["~keep"])
            XCTAssertTrue(MXSlidingSyncHasPersistedPosition(credentials))
            store.close()
        }

        let archives = try manager.contentsOfDirectory(at: quarantineURL, includingPropertiesForKeys: nil)
        let contents = try archives.map { try Data(contentsOf: $0) }
        XCTAssertEqual(contents.filter { $0 == badMessages }.count, 2)
        XCTAssertEqual(contents.filter { $0 == badOutgoing }.count, 2)
    }
}
