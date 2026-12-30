//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

public enum TrscLocalSearchKind: String, Sendable {
    case text
    case media
    case files
    case audio
    case audioAndFiles
    case links
    case any
}

public struct TrscLocalSearchHit: Equatable, Sendable {
    public let eventId: String
    public let roomId: String
    public let originServerTs: Int64
    public let senderId: String
    public let msgType: String
    public let isMedia: Bool
    public let body: String
    public let mediaUrl: String?
    public let fileName: String?
    public var byteSize: Int64?
    public var durationMs: Int64?
    public var isVoiceAudio: Bool
    public var isAudioContent: Bool
    public var attachmentUrl: String?
    public var mimeType: String?

    public init(
        eventId: String,
        roomId: String,
        originServerTs: Int64,
        senderId: String,
        msgType: String,
        isMedia: Bool,
        body: String,
        mediaUrl: String?,
        fileName: String?,
        byteSize: Int64? = nil,
        durationMs: Int64? = nil,
        isVoiceAudio: Bool = false,
        isAudioContent: Bool = false,
        attachmentUrl: String? = nil,
        mimeType: String? = nil
    ) {
        self.eventId = eventId
        self.roomId = roomId
        self.originServerTs = originServerTs
        self.senderId = senderId
        self.msgType = msgType
        self.isMedia = isMedia
        self.body = body
        self.mediaUrl = mediaUrl
        self.fileName = fileName
        self.byteSize = byteSize
        self.durationMs = durationMs
        self.isVoiceAudio = isVoiceAudio
        self.isAudioContent = isAudioContent
        self.attachmentUrl = attachmentUrl
        self.mimeType = mimeType
    }
}

public struct TrscLocalSearchPage: Equatable, Sendable {
    public let hits: [TrscLocalSearchHit]
    public let scanned: Int

    public init(hits: [TrscLocalSearchHit], scanned: Int) {
        self.hits = hits
        self.scanned = scanned
    }

    public static let empty = TrscLocalSearchPage(hits: [], scanned: 0)
}

public struct TrscLocalRoomMatches: Equatable, Sendable {
    public let eventIds: [String]
    public let timestamps: [Int64]
    public let total: Int

    public init(eventIds: [String], timestamps: [Int64], total: Int) {
        self.eventIds = eventIds
        self.timestamps = timestamps
        self.total = total
    }

    public static let empty = TrscLocalRoomMatches(eventIds: [], timestamps: [], total: 0)
}

public struct TrscLocalIndexStatus: Equatable, Sendable {
    public var indexedEvents = 0
    public var roomsPending = 0
    public var isRunning = false

    public init(indexedEvents: Int = 0, roomsPending: Int = 0, isRunning: Bool = false) {
        self.indexedEvents = indexedEvents
        self.roomsPending = roomsPending
        self.isRunning = isRunning
    }
}

public struct TrscSearchHistoryDepth: Equatable, Sendable {
    public var token: String?
    public var reachedStart = false
    public var isFull = false

    public init(token: String? = nil, reachedStart: Bool = false, isFull: Bool = false) {
        self.token = token
        self.reachedStart = reachedStart
        self.isFull = isFull
    }
}

public struct TrscRoomDeepening: Equatable, Sendable {
    public let indexedEvents: Int
    public let isFinished: Bool

    public init(indexedEvents: Int, isFinished: Bool) {
        self.indexedEvents = indexedEvents
        self.isFinished = isFinished
    }
}

public enum TrscLocalSearchTypes {
    public static let indexedMsgTypes: Set<String> = [
        kMXMessageTypeText, kMXMessageTypeNotice, kMXMessageTypeEmote,
        kMXMessageTypeImage, kMXMessageTypeVideo, kMXMessageTypeAudio, kMXMessageTypeFile,
    ]

    public static let mediaMsgTypes: Set<String> = [
        kMXMessageTypeImage, kMXMessageTypeVideo,
    ]

    public static let attachmentMsgTypes: Set<String> = [
        kMXMessageTypeImage, kMXMessageTypeVideo, kMXMessageTypeAudio, kMXMessageTypeFile,
    ]

    public static let formatVersion = 7
}

public enum TrscIndexableText {
    public static var transform: ((_ content: [String: Any], _ body: String) -> String)?

    public static var captionTransform: ((_ caption: String) -> String?)?

    public static func of(content: [String: Any]?, body: String) -> String {
        guard let transform, let content else { return body }
        return transform(content, body)
    }

    public static func caption(_ caption: String?) -> String? {
        guard let caption else { return nil }
        guard let captionTransform else { return caption }
        return captionTransform(caption)
    }
}

public enum TrscMediaCaption {
    public static func caption(body: String?, filename: String?) -> String? {
        guard let body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if let filename { return body == filename ? nil : body }
        return body.contains(" ") ? body : nil
    }
}

public enum TrscLocalSearchText {
    public static func normalizeForIndex(_ text: String) -> String {
        var out = " "
        var lastWasSeparator = true
        let decomposed = text.lowercased().decomposedStringWithCanonicalMapping
        for scalar in decomposed.unicodeScalars {
            if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                out.unicodeScalars.append(scalar)
                lastWasSeparator = false
            } else if scalar.properties.generalCategory == .nonspacingMark {
                continue
            } else if !lastWasSeparator {
                out.append(" ")
                lastWasSeparator = true
            }
        }
        if !lastWasSeparator { out.append(" ") }
        return out
    }

    public static func tokenizeQuery(_ query: String) -> [String] {
        normalizeForIndex(query).split(separator: " ").map(String.init)
    }

    public static func tokenizeChatQuery(_ query: String) -> [String] {
        var tokens: [String] = []
        for word in scanWords(in: query) {
            tokens.append(word.followsHash ? "#" + word.text : word.text)
        }
        return tokens
    }

    public static func satisfiesHashtags(body: String, tokens: [String]) -> Bool {
        var wanted: [String] = []
        for token in tokens where token.hasPrefix("#") { wanted.append(String(token.dropFirst())) }
        guard !wanted.isEmpty else { return true }
        var tagWords: [String] = []
        for word in scanWords(in: body) where word.followsHash { tagWords.append(word.text) }
        for tag in wanted {
            if !tagWords.contains(where: { $0.hasPrefix(tag) }) { return false }
        }
        return true
    }

    private static func scanWords(in text: String) -> [(text: String, followsHash: Bool)] {
        var words: [(text: String, followsHash: Bool)] = []
        var current = ""
        var followsHash = false
        var previousWasHash = false
        for scalar in text.lowercased().decomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                if current.isEmpty { followsHash = previousWasHash }
                current.unicodeScalars.append(scalar)
                previousWasHash = false
            } else if scalar.properties.generalCategory == .nonspacingMark {
                continue
            } else {
                if !current.isEmpty {
                    words.append((current, followsHash))
                    current = ""
                }
                previousWasHash = scalar == "#"
            }
        }
        if !current.isEmpty { words.append((current, followsHash)) }
        return words
    }
}

public enum TrscSearchLink {
    private static let webLink = try! NSRegularExpression(
        pattern: "https?://[^\\s<>\"«»]+",
        options: [.caseInsensitive]
    )
    private static let trailing: Set<Character> = [".", ",", ";", ":", "!", "?", "*", "'", "…", "]"]

    public static func first(in body: String) -> String? {
        let ns = body as NSString
        guard let match = webLink.firstMatch(in: body, options: [], range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        var value = ns.substring(with: match.range)
        while let last = value.last {
            if last == ")" {
                if value.dropLast().contains("(") { break }
            } else if !trailing.contains(last) {
                break
            }
            value.removeLast()
        }
        guard let scheme = value.range(of: "://"),
              value[scheme.upperBound...].isEmpty == false else { return nil }
        return value
    }

    public static func shown(_ url: String) -> String {
        var value = url.components(separatedBy: "://").dropFirst().joined(separator: "://")
        if value.hasPrefix("www.") { value.removeFirst(4) }
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    public static func site(_ url: String) -> String {
        shown(url)
            .components(separatedBy: "/").first?
            .components(separatedBy: "?").first?
            .components(separatedBy: "#").first ?? url
    }
}

enum TrscSearchViewOnce {
    static let contentKey = "tr.sc.view_once"

    static func isMarked(_ content: [AnyHashable: Any]?) -> Bool {
        guard let raw = content?[contentKey] else { return false }
        if let flag = raw as? Bool { return flag }
        if let number = raw as? NSNumber { return number.intValue != 0 }
        return false
    }
}

enum TrscSearchRetention {
    static let expiresAtKey = "im.trsc.expires_at"

    static func localDeadlineMs(of event: MXEvent) -> UInt64? {
        guard let stamp = event.unsignedData?.trscExpiresAt, stamp > 0 else { return nil }
        let origin = event.originServerTs
        var local = event.unsignedData?.ageLocalTs ?? kMXUndefinedTimestamp
        if local == 0 || local == kMXUndefinedTimestamp { local = event.ageLocalTs }
        guard origin != 0, origin != kMXUndefinedTimestamp, stamp > origin,
              local != 0, local != kMXUndefinedTimestamp else { return stamp }
        let (sum, overflow) = local.addingReportingOverflow(stamp - origin)
        return overflow ? stamp : sum
    }

    static func localDeadlineMs(
        originServerTs: UInt64,
        expiresAtMs: UInt64,
        ageMs: UInt64?,
        nowMs: UInt64
    ) -> UInt64? {
        guard expiresAtMs > 0 else { return nil }
        guard originServerTs > 0, expiresAtMs > originServerTs,
              let ageMs, ageMs > 0, ageMs < nowMs else { return expiresAtMs }
        let (sum, overflow) = (nowMs - ageMs).addingReportingOverflow(expiresAtMs - originServerTs)
        return overflow ? expiresAtMs : sum
    }

    static func nowMs(_ date: Date = Date()) -> UInt64 {
        UInt64(max(0, date.timeIntervalSince1970 * 1000))
    }
}

struct TrscIndexableEvent: Sendable {
    let eventId: String
    let roomId: String
    let originServerTs: Int64
    let senderId: String
    let msgType: String
    let body: String
    let mediaUrl: String?
    let fileName: String?
    let replacesEventId: String?
    var expiresAtMs: Int64? = nil
    var byteSize: Int64? = nil
    var durationMs: Int64? = nil
    var isVoiceAudio = false
    var isAudioContent = false
    var attachmentUrl: String? = nil
    var mimeType: String? = nil
}

struct TrscRoomEventKey: Hashable, Sendable {
    let roomId: String
    let eventId: String
}

struct TrscHistoryIndexResult: Sendable {
    let indexed: Bool
    let limitReached: Bool
}

struct TrscSearchIndexRow: Equatable, Sendable {
    var roomId: String
    var originServerTs: Int64
    var editTs: Int64?
    var editEventId: String?
    var senderId: String
    var msgType: String
    var body: String
    var normalizedBody: String
    var mediaUrl: String?
    var fileName: String?
    var expiresAtMs: Int64?
    var originalBody: String?
    var originalNormalizedBody: String?
    var originalMsgType: String?
    var originalMediaUrl: String?
    var originalFileName: String?
    var originalAttachmentUrl: String?
    var originalMimeType: String?
    var originalByteSize: Int64?
    var originalDurationMs: Int64?
    var originalIsVoiceAudio: Bool?
    var originalIsAudioContent: Bool?
    var byteSize: Int64?
    var durationMs: Int64?
    var isVoiceAudio = false
    var isAudioContent = false
    var attachmentUrl: String?
    var mimeType: String?
    var isHistory = false

    func isExpired(now: Int64) -> Bool {
        guard let expiresAtMs else { return false }
        return expiresAtMs <= now
    }

    func hit(eventId: String) -> TrscLocalSearchHit {
        TrscLocalSearchHit(
            eventId: eventId,
            roomId: roomId,
            originServerTs: originServerTs,
            senderId: senderId,
            msgType: msgType,
            isMedia: TrscLocalSearchTypes.mediaMsgTypes.contains(msgType),
            body: body,
            mediaUrl: mediaUrl,
            fileName: fileName,
            byteSize: byteSize,
            durationMs: durationMs,
            isVoiceAudio: isVoiceAudio,
            isAudioContent: isAudioContent,
            attachmentUrl: attachmentUrl,
            mimeType: mimeType
        )
    }
}
