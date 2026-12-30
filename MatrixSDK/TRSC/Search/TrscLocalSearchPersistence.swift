//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

protocol TrscLocalSearchPersisting: AnyObject {
    func upsert(eventId: String, row: TrscSearchIndexRow)
    func delete(eventId: String, roomId: String?)
    func addTombstone(eventId: String, roomId: String?)
    func removeEvents(inRoom roomId: String, throughTs: Int64)
    func purgeRoomsOutside(_ keepRoomIds: Set<String>)
    func purgeExpired(now: Int64)
    func saveHistoryDepth(roomId: String, depth: TrscSearchHistoryDepth, touched: Int)
    func removeHistory(roomId: String)
    func addPending(eventId: String, roomId: String, ts: Int64)
    func removePending(eventId: String, roomId: String)
    func clear()
    func flush()
}

struct TrscLocalSearchSnapshot {
    var rows: [String: TrscSearchIndexRow]
    var tombstones: Set<TrscRoomEventKey>
    var historyDepth: [String: TrscSearchHistoryDepth]
    var historyTouched: [String: Int]
    var pending: [String: Set<String>]
}

final class TrscLocalSearchPersistence: TrscLocalSearchPersisting {

    private enum Operation {
        case upsert(eventId: String, row: TrscSearchIndexRow)
        case delete(eventId: String, roomId: String?)
        case tombstone(eventId: String, roomId: String?)
        case removeEvents(roomId: String, throughTs: Int64)
        case purgeOutside(Set<String>)
        case purgeExpired(Int64)
        case history(roomId: String, depth: TrscSearchHistoryDepth, touched: Int)
        case removeHistory(String)
        case pending(eventId: String, roomId: String, ts: Int64)
        case removePending(eventId: String, roomId: String)
        case reset(formatVersion: Int, ownerUserId: String)
        case clear
    }

    private let databaseProvider: () -> MXSQLiteDatabase?
    private var database: MXSQLiteDatabase? { databaseProvider() }
    private let queue = DispatchQueue(label: "org.matrix.sdk.trsc.search.persistence")
    private let lock = NSLock()
    private static let maxAutomaticWriteRetries = 5
    private var pending: [Operation] = []
    private var scheduled = false
    private var writeFailures = 0
    private(set) var hasFTS = false

    init(databaseProvider: @escaping () -> MXSQLiteDatabase?) {
        self.databaseProvider = databaseProvider
    }

    convenience init(database: MXSQLiteDatabase) {
        self.init(databaseProvider: { database })
    }

    func load(formatVersion: Int, ownerUserId: String) -> TrscLocalSearchSnapshot {
        guard let database = database else {
            hasFTS = false
            return TrscLocalSearchSnapshot(rows: [:], tombstones: [], historyDepth: [:], historyTouched: [:], pending: [:])
        }
        prepareFTS()
        let meta = database.read { connection -> Any? in
            let version = (try? connection.string(forQuery: "SELECT value FROM trsc_search_meta WHERE key = 'format_version'")) ?? nil
            let owner = (try? connection.string(forQuery: "SELECT value FROM trsc_search_meta WHERE key = 'owner_user_id'")) ?? nil
            return [version as Any?, owner as Any?]
        } as? [Any?]
        let storedVersion = (meta?[0] as? String).flatMap(Int.init)
        let storedOwner = meta?[1] as? String
        guard storedVersion == formatVersion, storedOwner == ownerUserId else {
            reset(formatVersion: formatVersion, ownerUserId: ownerUserId)
            return TrscLocalSearchSnapshot(rows: [:], tombstones: [], historyDepth: [:], historyTouched: [:], pending: [:])
        }

        let loaded: [LoadedRow] = (database.read { connection -> Any? in
            let rows = try? connection.query(
                "SELECT event_id, room_id, ts, edit_ts, edit_event_id, sender, msg_type, body, norm_body, "
                    + "media_url, file_name, expires_at, original_body, original_norm_body, original_msg_type, "
                    + "original_media_url, original_file_name, original_attachment_url, original_mime_type, "
                    + "original_byte_size, original_duration_ms, original_is_voice, original_is_audio, "
                    + "byte_size, duration_ms, is_voice, is_audio, attachment_url, mime_type, is_history FROM trsc_search",
                bind: nil,
                row: { statement -> Any? in
                    guard let eventId = statement.text(at: 0), let roomId = statement.text(at: 1) else { return nil }
                    let row = TrscSearchIndexRow(
                        roomId: roomId,
                        originServerTs: statement.int64(at: 2),
                        editTs: statement.isNull(at: 3) ? nil : statement.int64(at: 3),
                        editEventId: statement.text(at: 4),
                        senderId: statement.text(at: 5) ?? "",
                        msgType: statement.text(at: 6) ?? "",
                        body: statement.text(at: 7) ?? "",
                        normalizedBody: statement.text(at: 8) ?? "",
                        mediaUrl: statement.text(at: 9),
                        fileName: statement.text(at: 10),
                        expiresAtMs: statement.isNull(at: 11) ? nil : statement.int64(at: 11),
                        originalBody: statement.text(at: 12),
                        originalNormalizedBody: statement.text(at: 13),
                        originalMsgType: statement.text(at: 14),
                        originalMediaUrl: statement.text(at: 15),
                        originalFileName: statement.text(at: 16),
                        originalAttachmentUrl: statement.text(at: 17),
                        originalMimeType: statement.text(at: 18),
                        originalByteSize: statement.isNull(at: 19) ? nil : statement.int64(at: 19),
                        originalDurationMs: statement.isNull(at: 20) ? nil : statement.int64(at: 20),
                        originalIsVoiceAudio: statement.isNull(at: 21) ? nil : statement.int64(at: 21) != 0,
                        originalIsAudioContent: statement.isNull(at: 22) ? nil : statement.int64(at: 22) != 0,
                        byteSize: statement.isNull(at: 23) ? nil : statement.int64(at: 23),
                        durationMs: statement.isNull(at: 24) ? nil : statement.int64(at: 24),
                        isVoiceAudio: statement.int64(at: 25) != 0,
                        isAudioContent: statement.int64(at: 26) != 0,
                        attachmentUrl: statement.text(at: 27),
                        mimeType: statement.text(at: 28),
                        isHistory: statement.int64(at: 29) != 0
                    )
                    return LoadedRow(eventId: eventId, row: row)
                }
            )
            return rows
        }) as? [LoadedRow] ?? []
        var rows: [String: TrscSearchIndexRow] = [:]
        rows.reserveCapacity(loaded.count)
        for item in loaded { rows[item.eventId] = item.row }

        let tombstones = Set((database.read { connection -> Any? in
            try? connection.query(
                "SELECT event_id, room_id FROM trsc_search_deleted",
                bind: nil,
                row: { statement -> Any? in
                    guard let eventId = statement.text(at: 0), let roomId = statement.text(at: 1) else { return nil }
                    return TrscRoomEventKey(roomId: roomId, eventId: eventId)
                }
            )
        }) as? [TrscRoomEventKey] ?? [])

        let history: [HistoryRow] = (database.read { connection -> Any? in
            try? connection.query(
                "SELECT room_id, token, reached_start, is_full, touched FROM trsc_search_history",
                bind: nil,
                row: { statement -> Any? in
                    guard let roomId = statement.text(at: 0) else { return nil }
                    return HistoryRow(
                        roomId: roomId,
                        depth: TrscSearchHistoryDepth(
                            token: statement.text(at: 1),
                            reachedStart: statement.int64(at: 2) != 0,
                            isFull: statement.int64(at: 3) != 0
                        ),
                        touched: Int(statement.int64(at: 4))
                    )
                }
            )
        }) as? [HistoryRow] ?? []
        var depths: [String: TrscSearchHistoryDepth] = [:]
        var touched: [String: Int] = [:]
        for item in history {
            depths[item.roomId] = item.depth
            touched[item.roomId] = item.touched
        }
        let pendingRows: [PendingRow] = (database.read { connection -> Any? in
            try? connection.query(
                "SELECT event_id, room_id FROM trsc_search_pending",
                bind: nil,
                row: { statement -> Any? in
                    guard let eventId = statement.text(at: 0), let roomId = statement.text(at: 1) else { return nil }
                    return PendingRow(eventId: eventId, roomId: roomId)
                }
            )
        }) as? [PendingRow] ?? []
        var pending: [String: Set<String>] = [:]
        for item in pendingRows {
            pending[item.roomId, default: []].insert(item.eventId)
        }
        return TrscLocalSearchSnapshot(rows: rows, tombstones: tombstones, historyDepth: depths, historyTouched: touched, pending: pending)
    }

    private func reset(formatVersion: Int, ownerUserId: String) {
        enqueue(.reset(formatVersion: formatVersion, ownerUserId: ownerUserId))
        flush()
    }

    private struct LoadedRow {
        let eventId: String
        let row: TrscSearchIndexRow
    }

    private struct HistoryRow {
        let roomId: String
        let depth: TrscSearchHistoryDepth
        let touched: Int
    }

    private struct PendingRow {
        let eventId: String
        let roomId: String
    }

    func upsert(eventId: String, row: TrscSearchIndexRow) { enqueue(.upsert(eventId: eventId, row: row)) }
    func delete(eventId: String, roomId: String?) { enqueue(.delete(eventId: eventId, roomId: roomId)) }
    func addTombstone(eventId: String, roomId: String?) { enqueue(.tombstone(eventId: eventId, roomId: roomId)) }
    func removeEvents(inRoom roomId: String, throughTs: Int64) { enqueue(.removeEvents(roomId: roomId, throughTs: throughTs)) }
    func purgeRoomsOutside(_ keepRoomIds: Set<String>) { enqueue(.purgeOutside(keepRoomIds)) }
    func purgeExpired(now: Int64) { enqueue(.purgeExpired(now)) }
    func saveHistoryDepth(roomId: String, depth: TrscSearchHistoryDepth, touched: Int) {
        enqueue(.history(roomId: roomId, depth: depth, touched: touched))
    }
    func removeHistory(roomId: String) { enqueue(.removeHistory(roomId)) }
    func addPending(eventId: String, roomId: String, ts: Int64) { enqueue(.pending(eventId: eventId, roomId: roomId, ts: ts)) }
    func removePending(eventId: String, roomId: String) {
        enqueue(.removePending(eventId: eventId, roomId: roomId))
    }

    func clear() {
        enqueue(.clear)
        flush()
    }

    private func enqueue(_ operation: Operation) {
        lock.lock()
        pending.append(operation)
        let shouldSchedule = !scheduled
        if shouldSchedule { scheduled = true }
        let delay = writeFailures > Self.maxAutomaticWriteRetries ? 5.0 : 0.15
        lock.unlock()
        if shouldSchedule {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.flushLocked(fromTimer: true)
            }
        }
    }

    func flush() {
        queue.sync { self.flushLocked() }
    }

    private func flushLocked(fromTimer: Bool = false) {
        lock.lock()
        let operations = pending
        pending.removeAll(keepingCapacity: false)
        if fromTimer { scheduled = false }
        lock.unlock()
        guard !operations.isEmpty else { return }
        let written = write { connection in
            for operation in operations {
                switch operation {
                case .upsert(let eventId, let row):
                    try Self.upsert(eventId: eventId, row: row, connection: connection)
                case .delete(let eventId, let roomId):
                    if let roomId {
                        try connection.run(
                            "DELETE FROM trsc_search WHERE event_id = ?1 AND room_id = ?2",
                            bind: { statement in
                                statement.bindText(eventId, at: 1)
                                statement.bindText(roomId, at: 2)
                            }
                        )
                    } else {
                        try connection.run(
                            "DELETE FROM trsc_search WHERE event_id = ?1",
                            bind: { $0.bindText(eventId, at: 1) }
                        )
                    }
                case .tombstone(let eventId, let roomId):
                    try Self.insertTombstone(eventId: eventId, roomId: roomId, connection: connection)
                case .removeEvents(let roomId, let throughTs):
                    try Self.removeEvents(roomId: roomId, throughTs: throughTs, connection: connection)
                case .purgeOutside(let keep):
                    try Self.purgeOutside(keep: keep, connection: connection)
                case .purgeExpired(let now):
                    try connection.run(
                        "INSERT OR IGNORE INTO trsc_search_deleted (event_id, rid, room_id) "
                            + "SELECT event_id, rid, room_id FROM trsc_search "
                            + "WHERE expires_at IS NOT NULL AND expires_at > 0 AND expires_at <= ?1",
                        bind: { $0.bindInt64(now, at: 1) }
                    )
                    try connection.run("DELETE FROM trsc_search WHERE expires_at IS NOT NULL AND expires_at > 0 AND expires_at <= ?1",
                                       bind: { $0.bindInt64(now, at: 1) })
                case .history(let roomId, let depth, let touched):
                    try Self.saveHistory(roomId: roomId, depth: depth, touched: touched, connection: connection)
                case .removeHistory(let roomId):
                    try connection.run("DELETE FROM trsc_search_history WHERE room_id = ?1", bind: { $0.bindText(roomId, at: 1) })
                case .pending(let eventId, let roomId, let ts):
                    try Self.savePending(eventId: eventId, roomId: roomId, ts: ts, connection: connection)
                case .removePending(let eventId, let roomId):
                    try connection.run(
                        "DELETE FROM trsc_search_pending WHERE event_id = ?1 AND room_id = ?2",
                        bind: { statement in
                            statement.bindText(eventId, at: 1)
                            statement.bindText(roomId, at: 2)
                        }
                    )
                case .reset(let formatVersion, let ownerUserId):
                    try connection.run("DELETE FROM trsc_search", bind: nil)
                    try connection.run("DELETE FROM trsc_search_history", bind: nil)
                    try connection.run("DELETE FROM trsc_search_deleted", bind: nil)
                    try connection.run("DELETE FROM trsc_search_pending", bind: nil)
                    try connection.run("DELETE FROM trsc_search_meta", bind: nil)
                    try connection.run(
                        "INSERT OR REPLACE INTO trsc_search_meta (key, value) VALUES ('format_version', ?1)",
                        bind: { $0.bindText(String(formatVersion), at: 1) }
                    )
                    try connection.run(
                        "INSERT OR REPLACE INTO trsc_search_meta (key, value) VALUES ('owner_user_id', ?1)",
                        bind: { $0.bindText(ownerUserId, at: 1) }
                    )
                case .clear:
                    try connection.run("DELETE FROM trsc_search", bind: nil)
                    try connection.run("DELETE FROM trsc_search_history", bind: nil)
                    try connection.run("DELETE FROM trsc_search_deleted", bind: nil)
                    try connection.run("DELETE FROM trsc_search_pending", bind: nil)
                    try connection.run("DELETE FROM trsc_search_meta", bind: nil)
                }
            }
        }
        guard !written else {
            lock.lock()
            writeFailures = 0
            lock.unlock()
            return
        }
        lock.lock()
        pending.insert(contentsOf: operations, at: 0)
        writeFailures += 1
        let attempt = writeFailures
        let shouldSchedule = !scheduled && attempt <= Self.maxAutomaticWriteRetries
        if shouldSchedule { scheduled = true }
        lock.unlock()
        if shouldSchedule {
            let delay = min(5.0, 0.15 * pow(2.0, Double(attempt - 1)))
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.flushLocked(fromTimer: true)
            }
        }
    }

    private func flushForRead() -> Bool {
        queue.sync { self.flushLocked() }
        lock.lock()
        let drained = pending.isEmpty
        lock.unlock()
        return drained
    }

    private static func upsert(eventId: String, row: TrscSearchIndexRow, connection: MXSQLiteConnection) throws {
        let sql = "INSERT INTO trsc_search ("
            + "event_id, rid, room_id, ts, sender, msg_type, body, norm_body, media_url, file_name, expires_at, "
            + "edit_ts, edit_event_id, original_body, original_norm_body, original_msg_type, original_media_url, "
            + "original_file_name, original_attachment_url, original_mime_type, original_byte_size, "
            + "original_duration_ms, original_is_voice, original_is_audio, byte_size, duration_ms, is_voice, is_audio, "
            + "attachment_url, mime_type, is_history) "
            + "VALUES (?1, COALESCE((SELECT rid FROM room WHERE room_id = ?3), 0), ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, "
            + "?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26, ?27, ?28, ?29, ?30, ?31) "
            + "ON CONFLICT(event_id) DO UPDATE SET "
            + "rid = excluded.rid, room_id = excluded.room_id, ts = excluded.ts, sender = excluded.sender, "
            + "msg_type = excluded.msg_type, body = excluded.body, norm_body = excluded.norm_body, "
            + "media_url = excluded.media_url, file_name = excluded.file_name, expires_at = excluded.expires_at, "
            + "edit_ts = excluded.edit_ts, edit_event_id = excluded.edit_event_id, "
            + "original_body = excluded.original_body, original_norm_body = excluded.original_norm_body, "
            + "original_msg_type = excluded.original_msg_type, original_media_url = excluded.original_media_url, "
            + "original_file_name = excluded.original_file_name, "
            + "original_attachment_url = excluded.original_attachment_url, "
            + "original_mime_type = excluded.original_mime_type, "
            + "original_byte_size = excluded.original_byte_size, "
            + "original_duration_ms = excluded.original_duration_ms, "
            + "original_is_voice = excluded.original_is_voice, "
            + "original_is_audio = excluded.original_is_audio, byte_size = excluded.byte_size, "
            + "duration_ms = excluded.duration_ms, is_voice = excluded.is_voice, is_audio = excluded.is_audio, "
            + "attachment_url = excluded.attachment_url, mime_type = excluded.mime_type, "
            + "is_history = excluded.is_history"
        try connection.run(sql) { statement in
            statement.bindText(eventId, at: 1)
            statement.bindText(row.roomId, at: 3)
            statement.bindInt64(row.originServerTs, at: 4)
            statement.bindText(row.senderId, at: 5)
            statement.bindText(row.msgType, at: 6)
            statement.bindText(row.body, at: 7)
            statement.bindText(row.normalizedBody, at: 8)
            bindText(row.mediaUrl, at: 9, to: statement)
            bindText(row.fileName, at: 10, to: statement)
            bindInt64(row.expiresAtMs, at: 11, to: statement)
            bindInt64(row.editTs, at: 12, to: statement)
            bindText(row.editEventId, at: 13, to: statement)
            bindText(row.originalBody, at: 14, to: statement)
            bindText(row.originalNormalizedBody, at: 15, to: statement)
            bindText(row.originalMsgType, at: 16, to: statement)
            bindText(row.originalMediaUrl, at: 17, to: statement)
            bindText(row.originalFileName, at: 18, to: statement)
            bindText(row.originalAttachmentUrl, at: 19, to: statement)
            bindText(row.originalMimeType, at: 20, to: statement)
            bindInt64(row.originalByteSize, at: 21, to: statement)
            bindInt64(row.originalDurationMs, at: 22, to: statement)
            bindBool(row.originalIsVoiceAudio, at: 23, to: statement)
            bindBool(row.originalIsAudioContent, at: 24, to: statement)
            bindInt64(row.byteSize, at: 25, to: statement)
            bindInt64(row.durationMs, at: 26, to: statement)
            statement.bindInt64(row.isVoiceAudio ? 1 : 0, at: 27)
            statement.bindInt64(row.isAudioContent ? 1 : 0, at: 28)
            bindText(row.attachmentUrl, at: 29, to: statement)
            bindText(row.mimeType, at: 30, to: statement)
            statement.bindInt64(row.isHistory ? 1 : 0, at: 31)
        }
    }

    private static func insertTombstone(eventId: String, roomId: String?, connection: MXSQLiteConnection) throws {
        try connection.run(
            "INSERT OR REPLACE INTO trsc_search_deleted (event_id, rid, room_id) "
                + "VALUES (?1, COALESCE((SELECT rid FROM room WHERE room_id = ?2), 0), COALESCE(?2, ''))",
            bind: { statement in
                statement.bindText(eventId, at: 1)
                bindText(roomId, at: 2, to: statement)
            }
        )
    }

    private static func removeEvents(roomId: String, throughTs: Int64, connection: MXSQLiteConnection) throws {
        try connection.run(
            "INSERT OR IGNORE INTO trsc_search_deleted (event_id, rid, room_id) "
                + "SELECT event_id, rid, room_id FROM trsc_search WHERE room_id = ?1 AND ts <= ?2",
            bind: { statement in
                statement.bindText(roomId, at: 1)
                statement.bindInt64(throughTs, at: 2)
            }
        )
        try connection.run("DELETE FROM trsc_search WHERE room_id = ?1 AND ts <= ?2", bind: { statement in
            statement.bindText(roomId, at: 1)
            statement.bindInt64(throughTs, at: 2)
        })
        try connection.run("DELETE FROM trsc_search_pending WHERE room_id = ?1 AND ts <= ?2", bind: { statement in
            statement.bindText(roomId, at: 1)
            statement.bindInt64(throughTs, at: 2)
        })
    }

    private static func purgeOutside(keep: Set<String>, connection: MXSQLiteConnection) throws {
        let list = Array(keep).sorted()
        let placeholders = list.indices.map { "?\($0 + 1)" }.joined(separator: ",")
        let whereClause = list.isEmpty ? "" : " WHERE room_id NOT IN (\(placeholders))"
        for table in ["trsc_search", "trsc_search_history", "trsc_search_deleted", "trsc_search_pending"] {
            try connection.run("DELETE FROM \(table)\(whereClause)", bind: { statement in
                for (offset, roomId) in list.enumerated() {
                    statement.bindText(roomId, at: Int32(offset + 1))
                }
            })
        }
    }

    private static func saveHistory(roomId: String, depth: TrscSearchHistoryDepth, touched: Int, connection: MXSQLiteConnection) throws {
        try connection.run(
            "INSERT OR REPLACE INTO trsc_search_history (rid, room_id, token, reached_start, is_full, touched) "
                + "VALUES (COALESCE((SELECT rid FROM room WHERE room_id = ?1), 0), ?1, ?2, ?3, ?4, ?5)",
            bind: { statement in
                statement.bindText(roomId, at: 1)
                bindText(depth.token, at: 2, to: statement)
                statement.bindInt64(depth.reachedStart ? 1 : 0, at: 3)
                statement.bindInt64(depth.isFull ? 1 : 0, at: 4)
                statement.bindInt64(Int64(touched), at: 5)
            }
        )
    }

    private static func bindText(_ value: String?, at index: Int, to statement: MXSQLiteStatement) {
        if let value { statement.bindText(value, at: Int32(index)) } else { statement.bindNull(at: Int32(index)) }
    }

    private static func bindInt64(_ value: Int64?, at index: Int, to statement: MXSQLiteStatement) {
        if let value { statement.bindInt64(value, at: Int32(index)) } else { statement.bindNull(at: Int32(index)) }
    }

    private static func bindBool(_ value: Bool?, at index: Int, to statement: MXSQLiteStatement) {
        if let value { statement.bindInt64(value ? 1 : 0, at: Int32(index)) } else { statement.bindNull(at: Int32(index)) }
    }

    private func prepareFTS() {
        guard let database = database, !database.readOnly else {
            hasFTS = false
            return
        }
        let names = (database.read { connection -> Any? in
            try? connection.query(
                "SELECT name FROM sqlite_master WHERE type IN ('table','trigger') AND name IN "
                    + "('trsc_search_fts','trsc_search_fts_ai','trsc_search_fts_ad','trsc_search_fts_au')",
                bind: nil,
                row: { $0.text(at: 0) }
            )
        } as? [String]) ?? []
        let hasTable = names.contains("trsc_search_fts")
        let hasTriggers = names.contains("trsc_search_fts_ai") && names.contains("trsc_search_fts_ad")
            && names.contains("trsc_search_fts_au")
        if hasTable && hasTriggers {
            hasFTS = true
            return
        }
        do {
            try database.writeSync { connection, errorPointer in
                do {
                    if !hasTable {
                        try connection.execute(
                            "CREATE VIRTUAL TABLE trsc_search_fts USING fts5(norm_body, content='trsc_search', "
                                + "content_rowid='rowid', tokenize='unicode61')"
                        )
                    }
                    try connection.execute(
                        "CREATE TRIGGER IF NOT EXISTS trsc_search_fts_ai AFTER INSERT ON trsc_search BEGIN "
                            + "INSERT INTO trsc_search_fts(rowid, norm_body) VALUES (new.rowid, new.norm_body); END"
                    )
                    try connection.execute(
                        "CREATE TRIGGER IF NOT EXISTS trsc_search_fts_ad AFTER DELETE ON trsc_search BEGIN "
                            + "INSERT INTO trsc_search_fts(trsc_search_fts, rowid, norm_body) "
                            + "VALUES('delete', old.rowid, old.norm_body); END"
                    )
                    try connection.execute(
                        "CREATE TRIGGER IF NOT EXISTS trsc_search_fts_au AFTER UPDATE ON trsc_search BEGIN "
                            + "INSERT INTO trsc_search_fts(trsc_search_fts, rowid, norm_body) "
                            + "VALUES('delete', old.rowid, old.norm_body); "
                            + "INSERT INTO trsc_search_fts(rowid, norm_body) VALUES (new.rowid, new.norm_body); END"
                    )
                    try connection.execute("INSERT INTO trsc_search_fts(trsc_search_fts) VALUES('rebuild')")
                    return true
                } catch {
                    errorPointer?.pointee = error as NSError
                    return false
                }
            }
            hasFTS = true
        } catch {
            hasFTS = false
            MXLog.debug("[TrscLocalSearchPersistence] FTS5 unavailable: \(error)")
        }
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
    ) -> TrscLocalSearchPage? {
        guard let database = database, flushForRead() else { return nil }
        return TrscLocalSearchSQLQuery(database: database, hasFTS: hasFTS).search(
            query: query, kind: kind, joinedRoomIds: joinedRoomIds, limit: limit, offset: offset,
            roomId: roomId, senderId: senderId, hiddenBefore: hiddenBefore, now: now
        )
    }

    func recent(
        kind: TrscLocalSearchKind,
        joinedRoomIds: Set<String>,
        limit: Int,
        offset: Int,
        hiddenBefore: [String: Int64],
        now: Int64
    ) -> TrscLocalSearchPage? {
        guard let database = database, flushForRead() else { return nil }
        return TrscLocalSearchSQLQuery(database: database, hasFTS: hasFTS).recent(
            kind: kind, joinedRoomIds: joinedRoomIds, limit: limit, offset: offset,
            hiddenBefore: hiddenBefore, now: now
        )
    }

    func count(
        query: String,
        kind: TrscLocalSearchKind,
        roomId: String?,
        senderId: String?,
        hiddenBefore: [String: Int64],
        now: Int64
    ) -> Int? {
        guard let database = database, flushForRead() else { return nil }
        return TrscLocalSearchSQLQuery(database: database, hasFTS: hasFTS).count(
            query: query, kind: kind, roomId: roomId, senderId: senderId,
            hiddenBefore: hiddenBefore, now: now
        )
    }

    func roomMatches(
        roomId: String,
        query: String,
        sender: String?,
        limit: Int,
        hiddenBefore: [String: Int64],
        now: Int64
    ) -> TrscLocalRoomMatches? {
        guard let database = database, flushForRead() else { return nil }
        return TrscLocalSearchSQLQuery(database: database, hasFTS: hasFTS).roomMatches(
            roomId: roomId, query: query, sender: sender, limit: limit,
            hiddenBefore: hiddenBefore, now: now
        )
    }

    private static func savePending(eventId: String, roomId: String, ts: Int64, connection: MXSQLiteConnection) throws {
        try connection.run(
            "INSERT OR REPLACE INTO trsc_search_pending (event_id, rid, room_id, ts) "
                + "VALUES (?1, COALESCE((SELECT rid FROM room WHERE room_id = ?2), 0), ?2, ?3)",
            bind: { statement in
                statement.bindText(eventId, at: 1)
                statement.bindText(roomId, at: 2)
                statement.bindInt64(ts, at: 3)
            }
        )
    }

    @discardableResult
    private func write(_ body: @escaping (MXSQLiteConnection) throws -> Void) -> Bool {
        guard let database = database else { return false }
        do {
            try withoutActuallyEscaping(body) { escaping in
                try database.writeSync { connection, errorPointer in
                    do {
                        try escaping(connection)
                        return true
                    } catch {
                        errorPointer?.pointee = error as NSError
                        return false
                    }
                }
            }
            return true
        } catch {
            MXLog.debug("[TrscLocalSearchPersistence] write failed: \(error)")
            return false
        }
    }
}
