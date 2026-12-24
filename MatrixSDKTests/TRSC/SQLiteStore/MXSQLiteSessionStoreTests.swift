//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import MatrixSDK
import XCTest

/// Стор сессии при включённом флаге (iP9): первое открытие переносит неотправленные и черновики из MXFileStore
/// и удаляет его папку и сводки; повторное — ничего не делает; выключение флага стирает базу и ключ.
final class MXSQLiteSessionStoreTests: XCTestCase {
    private var sandbox: MXSQLiteTestSandbox!
    private var legacy: URL!
    private let userId = "@session-store:example.org"
    private let roomA = "!a:example.org"
    private let roomB = "!b:example.org"

    override func setUp() {
        super.setUp()
        sandbox = MXSQLiteTestSandbox(name)
        legacy = sandbox.directory.appendingPathComponent("MXFileStore/\(userId)", isDirectory: true)
    }

    override func tearDown() {
        sandbox.remove()
        MXSQLiteSessionStore.clearOpenFailure(forUserId: userId)
        super.tearDown()
    }

    // MARK: - Helpers

    private var credentials: MXCredentials {
        MXCredentials(homeServer: "https://example.org", userId: userId, accessToken: "token")
    }

    private func makeStore() -> MXSQLiteSessionStore {
        let store = MXSQLiteSessionStore(keyProvider: sandbox.keys, rootDirectory: sandbox.directory, readOnly: false)
        store.legacyFileStoreURL = legacy
        return store
    }

    private func open(_ store: MXSQLiteStore) throws {
        let done = expectation(description: "open")
        var openError: Error?
        store.open(with: credentials, onComplete: { done.fulfill() }, failure: { error in
            openError = error
            done.fulfill()
        })
        wait(for: [done], timeout: 10)
        if let openError { throw openError }
    }

    private func writeLegacyRoom(_ roomId: String, outgoing: [String], draft: String?) throws {
        let folder = legacy.appendingPathComponent("rooms/\(roomId)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if !outgoing.isEmpty {
            let store = MXFileRoomOutgoingMessagesStore()
            for localId in outgoing {
                let echo = MXSQLiteStoreHarness.message(eventId: localId, roomId: roomId, body: localId)
                echo.sentState = MXEventSentStateFailed
                store.storeOutgoingMessage(echo)
            }
            try NSKeyedArchiver.archivedData(withRootObject: store, requiringSecureCoding: false)
                .write(to: folder.appendingPathComponent("outgoingMessages"))
        }
        let roomStore = MXFileRoomStore()
        for index in 0..<20 {
            roomStore.store(MXSQLiteStoreHarness.message(eventId: "$h\(index)", roomId: roomId), direction: .forwards)
        }
        if let draft {
            roomStore.partialAttributedTextMessage = NSAttributedString(string: draft)
        }
        try NSKeyedArchiver.archivedData(withRootObject: roomStore, requiringSecureCoding: false)
            .write(to: folder.appendingPathComponent("messages"))
    }

    private func count(_ store: MXSQLiteStore, _ sql: String) -> Int64 {
        store.database?.readValue { $0.scalarInt(sql) } ?? -1
    }

    // MARK: - Tests

    func testInterruptedFileStoreCommitKeepsOnlyCopyOfOutgoingMessage() throws {
        try writeLegacyRoom(roomA, outgoing: ["~pending"], draft: nil)
        let path = "rooms/\(roomA)/outgoingMessages"
        let current = legacy.appendingPathComponent(path)
        let backup = legacy.appendingPathComponent("backup/token/\(path)")
        let manager = FileManager.default
        try manager.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(at: current, to: backup)
        let original = try Data(contentsOf: backup)

        let store = makeStore()
        XCTAssertThrowsError(try open(store))
        store.close()
        XCTAssertEqual(try Data(contentsOf: backup), original)
        guard manager.fileExists(atPath: backup.path) else { return }

        // Имитируем завершившееся восстановление MXFileStore и повторяем перенос.
        try manager.moveItem(at: backup, to: current)
        try manager.removeItem(at: legacy.appendingPathComponent("backup"))
        let reopened = makeStore()
        try open(reopened)
        defer { reopened.close() }
        XCTAssertEqual(reopened.outgoingMessages(inRoom: roomA)?.compactMap(\.eventId), ["~pending"])
    }

    func testFirstOpenMovesOutgoingAndDraftsAndRemovesTheFileStore() throws {
        try writeLegacyRoom(roomA, outgoing: ["~a1", "~a2"], draft: "draft A")
        try writeLegacyRoom(roomB, outgoing: [], draft: "draft B")

        let store = makeStore()
        try open(store)

        // Перенос уже на диске к моменту onComplete: сессия монтируется с неотправленными и черновиками.
        XCTAssertEqual(store.outgoingMessages(inRoom: roomA)?.compactMap(\.eventId), ["~a1", "~a2"])
        XCTAssertEqual(store.partialAttributedTextMessage(ofRoom: roomB)?.string, "draft B")
        XCTAssertEqual(store.legacyImportResult?.outgoingCount, 2)
        XCTAssertEqual(store.legacyImportResult?.draftCount, 2)
        XCTAssertEqual(count(store, "SELECT COUNT(*) FROM event"), 0, "история не переносится — её принесёт синк")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path), "папка MXFileStore удалена после переноса")
        XCTAssertNil(store.eventStreamToken, "новая база пустая: первый синк — начальный")
        XCTAssertEqual(store.roomSummaryStore.countOfRooms, 0, "сводки старого стора сброшены, иначе позиция Sliding Sync восстановится")

        store.close()
        let reopened = makeStore()
        try open(reopened)
        XCTAssertEqual(reopened.outgoingMessages(inRoom: roomA)?.count, 2)
        XCTAssertEqual(reopened.partialAttributedTextMessage(ofRoom: roomA)?.string, "draft A")
        XCTAssertEqual(reopened.legacyImportResult?.skipped ?? true, true, "второе открытие ничего не переносит")
        reopened.close()
    }

    func testOpenWithoutFileStoreGivesAnEmptyStore() throws {
        let store = makeStore()
        try open(store)
        XCTAssertNil(store.legacyImportResult, "папки нет — переноса нет")
        XCTAssertEqual(store.roomIds.count, 0)
        XCTAssertTrue(MXSQLiteStore.hasDatabase(forUserId: userId, rootDirectory: sandbox.directory))
        store.close()
    }

    func testFileStoreLeftAfterAnInterruptedSwitchIsRemovedWithoutDuplicates() throws {
        try writeLegacyRoom(roomA, outgoing: ["~a1"], draft: "first")
        let store = makeStore()
        try open(store)
        store.close()

        // Процесс умер между переносом и удалением папки: она снова на месте.
        try writeLegacyRoom(roomA, outgoing: ["~a1"], draft: "first")
        let reopened = makeStore()
        try open(reopened)
        XCTAssertEqual(reopened.outgoingMessages(inRoom: roomA)?.count, 1, "отметка в meta: второй раз не переносится")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        reopened.close()
    }

    func testDeactivationRemovesTheDatabaseAndTheKey() throws {
        let store = makeStore()
        try open(store)
        store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "x"))
        store.close()
        XCTAssertTrue(MXSQLiteStore.hasDatabase(forUserId: userId, rootDirectory: sandbox.directory))

        try MXSQLiteSessionStore.deactivate(for: credentials, rootDirectory: sandbox.directory,
                                             keyProvider: sandbox.keys, legacyFileStoreURL: legacy)

        XCTAssertFalse(MXSQLiteStore.hasDatabase(forUserId: userId, rootDirectory: sandbox.directory))
        let identifier = MXSQLiteStore.keyIdentifier(forUserId: userId)
        XCTAssertThrowsError(try sandbox.keys.keyMaterial(forIdentifier: identifier, create: false), "ключ удалён")
    }

    func testDeactivationWithEmptyUserIdIsANoOp() {
        let empty = MXCredentials(homeServer: "https://example.org", userId: "", accessToken: "token")
        XCTAssertTrue(MXSQLiteSessionStore.deactivate(for: empty, rootDirectory: sandbox.directory, keyProvider: sandbox.keys))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testFlushReportsWhenItCannotWrite() throws {
        let store = makeStore()
        XCTAssertThrowsError(try store.flushWithError())
        try open(store)
        defer { store.close() }
        store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "pending"))
        let database = try XCTUnwrap(store.database)
        try database.writer { _ in
            XCTAssertThrowsError(try store.flushWithError())
        }
        XCTAssertEqual(count(store, "SELECT COUNT(*) FROM room WHERE draft IS NOT NULL"), 0)
        try store.flushWithError()
        XCTAssertEqual(count(store, "SELECT COUNT(*) FROM room WHERE draft IS NOT NULL"), 1)

        let reader = MXSQLiteStore(keyProvider: sandbox.keys, rootDirectory: sandbox.directory, readOnly: true)
        try open(reader)
        defer { reader.close() }
        XCTAssertThrowsError(try reader.flushWithError())
    }

    func testFlushWaitsForQueuedCommit() throws {
        try assertFlushWaitsForQueuedCommit(rejectingWrite: false)
    }

    func testFlushReportsQueuedCommitFailureAndCanRetry() throws {
        try assertFlushWaitsForQueuedCommit(rejectingWrite: true)
    }

    private func assertFlushWaitsForQueuedCommit(rejectingWrite: Bool) throws {
        let store = makeStore()
        try open(store)
        defer { store.close() }
        let database = try XCTUnwrap(store.database)
        if rejectingWrite {
            try database.exec("CREATE TRIGGER reject_draft BEFORE UPDATE OF draft ON room BEGIN SELECT RAISE(ABORT, 'rejected draft'); END")
        }

        let writerBlocked = expectation(description: "writer is blocked")
        let releaseWriter = DispatchSemaphore(value: 0)
        database.write({ _, _ in
            writerBlocked.fulfill()
            return releaseWriter.wait(timeout: .now() + 10) == .success
        }, completion: nil)
        wait(for: [writerBlocked], timeout: 5)
        store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "queued"))
        store.commit()

        let flushStarted = expectation(description: "flush started")
        let flushFinished = DispatchSemaphore(value: 0)
        let flushChecked = expectation(description: "flush result checked")
        DispatchQueue.global(qos: .userInitiated).async {
            flushStarted.fulfill()
            do {
                try store.flushWithError()
                XCTAssertFalse(rejectingWrite, "Flush must report the queued transaction's failure")
            } catch {
                XCTAssertTrue(rejectingWrite, "Unexpected flush error: \(error)")
            }
            flushFinished.signal()
            flushChecked.fulfill()
        }
        wait(for: [flushStarted], timeout: 5)
        XCTAssertEqual(flushFinished.wait(timeout: .now() + .milliseconds(150)), .timedOut)
        releaseWriter.signal()
        wait(for: [flushChecked], timeout: 5)

        if rejectingWrite {
            XCTAssertEqual(count(store, "SELECT COUNT(*) FROM room WHERE draft IS NOT NULL"), 0)
            try database.exec("DROP TRIGGER reject_draft")
            try store.flushWithError()
        }
        XCTAssertEqual(count(store, "SELECT COUNT(*) FROM room WHERE draft IS NOT NULL"), 1)
    }

    func testDeactivationRejectsDestinationsInsideTheDatabaseDirectory() throws {
        let store = makeStore()
        try open(store)
        store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "draft"))
        store.close()

        let databaseDirectory = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory).deletingLastPathComponent()
        let alias = sandbox.directory.appendingPathComponent("database-alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: databaseDirectory)
        for destination in [databaseDirectory, databaseDirectory.appendingPathComponent("nested/export"),
                            alias.appendingPathComponent("nested/export")] {
            XCTAssertThrowsError(try MXSQLiteSessionStore.deactivate(for: credentials, rootDirectory: sandbox.directory,
                                                                      keyProvider: sandbox.keys, legacyFileStoreURL: destination)) { error in
                XCTAssertEqual((error as NSError).code, MXSQLiteDeactivationError.Code.exportFailed.rawValue)
            }
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: databaseDirectory.appendingPathComponent("rooms").path))
        XCTAssertTrue(MXSQLiteStore.hasDatabase(forUserId: userId, rootDirectory: sandbox.directory))
        let reopened = makeStore()
        try open(reopened)
        XCTAssertEqual(reopened.partialAttributedTextMessage(ofRoom: roomA)?.string, "draft")
        reopened.close()
    }

    func testDeactivationRejectsRoomDirectorySymlinksIntoSQLite() throws {
        let store = makeStore()
        try open(store)
        store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "draft"))
        store.close()

        let databaseDirectory = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory).deletingLastPathComponent()
        let payload = databaseDirectory.appendingPathComponent("payload", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: payload, withIntermediateDirectories: false)
        for directory in ["rooms", "rooms/\(roomA)"] {
            let destination = sandbox.directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let link = destination.appendingPathComponent(directory, isDirectory: true)
            try manager.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: link, withDestinationURL: payload)

            XCTAssertThrowsError(try MXSQLiteSessionStore.deactivate(for: credentials, rootDirectory: sandbox.directory,
                                                                      keyProvider: sandbox.keys, legacyFileStoreURL: destination)) { error in
                XCTAssertEqual((error as NSError).code, MXSQLiteDeactivationError.Code.exportFailed.rawValue)
                let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
                XCTAssertEqual(underlying?.localizedDescription, "Rollback path passes through the SQLite account directory")
            }
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: payload.path), [])
            XCTAssertFalse(manager.fileExists(atPath: destination.appendingPathComponent("MXFileStore").path))
            XCTAssertTrue(MXSQLiteStore.hasDatabase(forUserId: userId, rootDirectory: sandbox.directory))
        }
        let reopened = makeStore()
        try open(reopened)
        XCTAssertEqual(reopened.partialAttributedTextMessage(ofRoom: roomA)?.string, "draft")
        reopened.close()
    }

    func testDeactivationRejectsPathsThatEnterAndLeaveSQLiteThroughSymlinks() throws {
        let store = makeStore()
        try open(store)
        store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "draft"))
        store.close()

        let databaseDirectory = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory).deletingLastPathComponent()
        let export = sandbox.directory.appendingPathComponent("export", isDirectory: true)
        let outboundLink = databaseDirectory.appendingPathComponent("outbound", isDirectory: true)
        let indirectLink = sandbox.directory.appendingPathComponent("indirect", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: export, withIntermediateDirectories: false)
        try manager.createSymbolicLink(atPath: outboundLink.path, withDestinationPath: "../export")
        try manager.createSymbolicLink(at: indirectLink, withDestinationURL: outboundLink)

        for destination in [outboundLink, indirectLink, indirectLink.appendingPathComponent("nested")] {
            XCTAssertThrowsError(try MXSQLiteSessionStore.deactivate(for: credentials, rootDirectory: sandbox.directory,
                                                                      keyProvider: sandbox.keys, legacyFileStoreURL: destination)) { error in
                XCTAssertEqual((error as NSError).code, MXSQLiteDeactivationError.Code.exportFailed.rawValue)
                let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
                XCTAssertEqual(underlying?.localizedDescription, "Rollback path passes through the SQLite account directory")
            }
            XCTAssertTrue(MXSQLiteStore.hasDatabase(forUserId: userId, rootDirectory: sandbox.directory))
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: export.path), [])
        }

        let safeLink = sandbox.directory.appendingPathComponent("safe", isDirectory: true)
        try manager.createSymbolicLink(atPath: safeLink.path, withDestinationPath: "export")
        let safeDestination = safeLink.appendingPathComponent("nested", isDirectory: true)
        try MXSQLiteSessionStore.deactivate(for: credentials, rootDirectory: sandbox.directory,
                                             keyProvider: sandbox.keys, legacyFileStoreURL: safeDestination)
        XCTAssertFalse(MXSQLiteStore.hasDatabase(forUserId: userId, rootDirectory: sandbox.directory))
        let archive = try Data(contentsOf: safeDestination.appendingPathComponent("rooms/\(roomA)/messages"))
        let roomStore = try NSKeyedUnarchiver.unarchiveTopLevelObjectWithData(archive) as? MXFileRoomStore
        XCTAssertEqual(roomStore?.partialAttributedTextMessage?.string, "draft")
    }

    func testUnreadableSQLiteDataKeepsDatabaseAndKey() throws {
        let store = makeStore()
        try open(store)
        store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "draft"))
        store.flush()
        try XCTUnwrap(store.database).exec("UPDATE room SET draft = X'FF'")
        store.close()

        XCTAssertThrowsError(try MXSQLiteSessionStore.deactivate(for: credentials, rootDirectory: sandbox.directory,
                                                                  keyProvider: sandbox.keys, legacyFileStoreURL: legacy)) { error in
            XCTAssertEqual((error as NSError).code, MXSQLiteDeactivationError.Code.unreadable.rawValue)
        }
        XCTAssertTrue(MXSQLiteStore.hasDatabase(forUserId: userId, rootDirectory: sandbox.directory))
        XCTAssertNoThrow(try sandbox.keys.keyMaterial(forIdentifier: MXSQLiteStore.keyIdentifier(forUserId: userId), create: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testInterruptedRollbackKeepsSQLiteUntilAllFilesAreDurable() throws {
        let store = makeStore()
        try open(store)
        store.storePartialAttributedTextMessage(forRoom: roomA, partialAttributedTextMessage: NSAttributedString(string: "draft"))
        store.close()

        let metadata = legacy.appendingPathComponent("MXFileStore", isDirectory: true)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        XCTAssertThrowsError(try MXSQLiteSessionStore.deactivate(for: credentials, rootDirectory: sandbox.directory,
                                                                  keyProvider: sandbox.keys, legacyFileStoreURL: legacy)) { error in
            XCTAssertEqual((error as NSError).code, MXSQLiteDeactivationError.Code.exportFailed.rawValue)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("rooms/\(roomA)/messages").path))
        XCTAssertTrue(MXSQLiteStore.hasDatabase(forUserId: userId, rootDirectory: sandbox.directory))
        XCTAssertNoThrow(try sandbox.keys.keyMaterial(forIdentifier: MXSQLiteStore.keyIdentifier(forUserId: userId), create: false))

        try FileManager.default.removeItem(at: metadata)
        try MXSQLiteSessionStore.deactivate(for: credentials, rootDirectory: sandbox.directory,
                                             keyProvider: sandbox.keys, legacyFileStoreURL: legacy)
        XCTAssertFalse(MXSQLiteStore.hasDatabase(forUserId: userId, rootDirectory: sandbox.directory))
    }

    func testLegacyImportFailureSurvivesSuccessfulRollback() throws {
        let room = legacy.appendingPathComponent("rooms/\(roomA)", isDirectory: true)
        try FileManager.default.createDirectory(at: room, withIntermediateDirectories: true)
        try Data("corrupt archive".utf8).write(to: room.appendingPathComponent("messages"))
        let store = makeStore()
        XCTAssertThrowsError(try open(store))
        store.close()
        XCTAssertTrue(MXSQLiteSessionStore.hasOpenFailure(forUserId: userId))

        try writeLegacyRoom(roomA, outgoing: [], draft: "restored")
        try MXSQLiteSessionStore.deactivate(for: credentials, rootDirectory: sandbox.directory,
                                             keyProvider: sandbox.keys, legacyFileStoreURL: legacy)
        XCTAssertTrue(MXSQLiteSessionStore.hasOpenFailure(forUserId: userId))
        MXSQLiteSessionStore.clearOpenFailure(forUserId: userId)
        XCTAssertFalse(MXSQLiteSessionStore.hasOpenFailure(forUserId: userId))
    }

    func testFailedOpenIsRememberedSoTheNextLaunchFallsBack() throws {
        MXSQLiteSessionStore.clearOpenFailure(forUserId: userId)
        XCTAssertFalse(MXSQLiteSessionStore.hasOpenFailure(forUserId: userId))
        // Каталог базы занят обычным файлом: открыть нельзя.
        let url = MXSQLiteStore.databaseURL(forUserId: userId, rootDirectory: sandbox.directory)
        try Data("x".utf8).write(to: url.deletingLastPathComponent())
        let store = makeStore()
        XCTAssertThrowsError(try open(store))
        XCTAssertTrue(MXSQLiteSessionStore.hasOpenFailure(forUserId: userId))
        MXSQLiteSessionStore.clearOpenFailure(forUserId: userId)
    }
}
