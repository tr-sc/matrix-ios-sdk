//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

public enum TrscSearchServerMedia {
    public static let pageSize = 20
    public static let maxEmptyPages = 4

    public struct Auth: Sendable {
        public let base: String
        public let accessToken: String

        public init(base: String, accessToken: String) {
            self.base = base
            self.accessToken = accessToken
        }
    }

    @MainActor
    public static func auth(for session: MXSession) -> Auth? {
        guard let credentials = session.credentials,
              let homeserver = credentials.homeServer,
              let token = credentials.accessToken else { return nil }
        let base = homeserver.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !base.isEmpty else { return nil }
        return Auth(base: base, accessToken: token)
    }

    public static func page(
        roomId: String,
        from: String?,
        auth: Auth,
        hiddenBefore: UInt64,
        nowMs: UInt64,
        limit: Int = pageSize
    ) async -> TrscSearchServerMediaPage? {
        await requestPage(roomId: roomId, from: from, auth: auth, limit: limit) { event in
            hit(from: event, roomId: roomId, hiddenBefore: hiddenBefore, nowMs: nowMs)
        }
    }

    public static func uploadsPage(
        roomId: String,
        from: String?,
        auth: Auth,
        hiddenBefore: UInt64,
        nowMs: UInt64,
        limit: Int = pageSize
    ) async -> TrscSearchServerMediaPage? {
        await requestPage(roomId: roomId, from: from, auth: auth, limit: limit) { event in
            uploadHit(from: event, roomId: roomId, hiddenBefore: hiddenBefore, nowMs: nowMs)
        }
    }

    private static func requestPage(
        roomId: String,
        from: String?,
        auth: Auth,
        limit: Int,
        parse: ([String: Any]) -> TrscLocalSearchHit?
    ) async -> TrscSearchServerMediaPage? {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        guard let encodedRoom = roomId.addingPercentEncoding(withAllowedCharacters: allowed),
              var components = URLComponents(string: "\(auth.base)/_matrix/client/v3/rooms/\(encodedRoom)/messages") else {
            return nil
        }
        let filter: [String: Any] = [
            "types": ["m.room.message"],
            "contains_url": true,
        ]
        guard let filterData = try? JSONSerialization.data(withJSONObject: filter),
              let filterString = String(data: filterData, encoding: .utf8) else { return nil }
        var items = [
            URLQueryItem(name: "dir", value: "b"),
            URLQueryItem(name: "limit", value: String(max(1, limit))),
            URLQueryItem(name: "filter", value: filterString),
        ]
        if let from { items.append(URLQueryItem(name: "from", value: from)) }
        components.queryItems = items
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200 ..< 300).contains(http.statusCode),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let chunk = object["chunk"] as? [[String: Any]] else { return nil }
        var hits: [TrscLocalSearchHit] = []
        for event in chunk {
            guard let hit = parse(event) else { continue }
            hits.append(hit)
        }
        let next = (object["end"] as? String)?.trscSearchNonEmpty
        return TrscSearchServerMediaPage(hits: hits, next: next)
    }

    public static func hit(
        from event: [String: Any],
        roomId: String,
        hiddenBefore: UInt64,
        nowMs: UInt64
    ) -> TrscLocalSearchHit? {
        guard let hit = uploadHit(from: event, roomId: roomId, hiddenBefore: hiddenBefore, nowMs: nowMs),
              hit.isMedia else { return nil }
        return hit
    }

    public static func uploadHit(
        from event: [String: Any],
        roomId: String,
        hiddenBefore: UInt64,
        nowMs: UInt64
    ) -> TrscLocalSearchHit? {
        guard (event["type"] as? String) == "m.room.message",
              let eventId = (event["event_id"] as? String)?.trscSearchNonEmpty,
              let sender = (event["sender"] as? String)?.trscSearchNonEmpty,
              let content = event["content"] as? [String: Any],
              let msgType = (content["msgtype"] as? String)?.trscSearchNonEmpty,
              TrscLocalSearchTypes.attachmentMsgTypes.contains(msgType),
              !TrscSearchViewOnce.isMarked(content),
              !TrscSearchViewOnce.isMarked(content["m.new_content"] as? [String: Any]) else { return nil }
        if (content["m.relates_to"] as? [String: Any])?["rel_type"] as? String == MXEventRelationTypeReplace {
            return nil
        }
        if content["m.new_content"] != nil { return nil }
        let ts = (event["origin_server_ts"] as? NSNumber)?.int64Value ?? 0
        if hiddenBefore > 0, UInt64(max(0, ts)) <= hiddenBefore { return nil }
        if let unsigned = event["unsigned"] as? [String: Any],
           let expiresAt = (unsigned[TrscSearchRetention.expiresAtKey] as? NSNumber)?.uint64Value,
           let deadline = TrscSearchRetention.localDeadlineMs(
               originServerTs: UInt64(max(0, ts)),
               expiresAtMs: expiresAt,
               ageMs: (unsigned["age"] as? NSNumber)?.uint64Value,
               nowMs: nowMs
           ),
           deadline <= nowMs {
            return nil
        }
        let info = content["info"] as? [String: Any]
        let fileName = (content["filename"] as? String)?.trscSearchNonEmpty
            ?? (content["body"] as? String)?.trscSearchNonEmpty
        let body = fileName ?? (content["body"] as? String) ?? ""
        let url = (content["url"] as? String)?.trscSearchNonEmpty
        let thumb = (info?["thumbnail_url"] as? String)?.trscSearchNonEmpty
        let isMedia = TrscLocalSearchTypes.mediaMsgTypes.contains(msgType)
        let mediaUrl: String?
        if msgType == kMXMessageTypeVideo {
            mediaUrl = thumb ?? url
        } else if isMedia {
            mediaUrl = url
        } else {
            mediaUrl = nil
        }
        let mime = (info?["mimetype"] as? String) ?? (content["mimetype"] as? String)
        return TrscLocalSearchHit(
            eventId: eventId,
            roomId: roomId,
            originServerTs: ts,
            senderId: sender,
            msgType: msgType,
            isMedia: isMedia,
            body: body,
            mediaUrl: mediaUrl,
            fileName: fileName,
            byteSize: (info?["size"] as? NSNumber)?.int64Value,
            durationMs: (info?["duration"] as? NSNumber)?.int64Value
                ?? (content["duration"] as? NSNumber)?.int64Value,
            isVoiceAudio: TrscIndexableEvent.isVoiceAudio(msgType: msgType, content: content),
            isAudioContent: TrscIndexableEvent.isAudioContent(msgType: msgType, mime: mime, fileName: fileName),
            attachmentUrl: url,
            mimeType: mime
        )
    }

    public static func loadRoom(
        roomId: String,
        token: String?,
        query: String,
        auth: Auth,
        hiddenBefore: UInt64,
        nowMs: UInt64,
        maxPages: Int = maxEmptyPages
    ) async -> TrscSearchServerMediaRoomResult {
        await loadRoom(roomId: roomId, token: token, query: query, maxPages: maxPages) { from in
            await page(roomId: roomId, from: from, auth: auth, hiddenBefore: hiddenBefore, nowMs: nowMs)
        }
    }

    public static func loadRoom(
        roomId: String,
        token: String?,
        query: String,
        maxPages: Int = maxEmptyPages,
        loadPage: (String?) async -> TrscSearchServerMediaPage?
    ) async -> TrscSearchServerMediaRoomResult {
        var current = token
        var hits: [TrscLocalSearchHit] = []
        var failed = false
        for _ in 0..<max(1, maxPages) {
            guard let page = await loadPage(current) else {
                failed = true
                break
            }
            if query.isEmpty {
                hits += page.hits
            } else {
                hits += page.hits.filter { hit in
                    (hit.fileName ?? hit.body).localizedCaseInsensitiveContains(query)
                }
            }
            current = page.next
            if current == nil { break }
            if !hits.isEmpty { break }
        }
        return TrscSearchServerMediaRoomResult(roomId: roomId, hits: hits, token: current, failed: failed)
    }
}

public struct TrscSearchServerMediaPage: Sendable {
    public let hits: [TrscLocalSearchHit]
    public let next: String?

    public init(hits: [TrscLocalSearchHit], next: String?) {
        self.hits = hits
        self.next = next
    }
}

public struct TrscSearchServerMediaRoomResult: Equatable, Sendable {
    public let roomId: String
    public let hits: [TrscLocalSearchHit]
    public let token: String?
    public let failed: Bool

    public init(roomId: String, hits: [TrscLocalSearchHit], token: String?, failed: Bool) {
        self.roomId = roomId
        self.hits = hits
        self.token = token
        self.failed = failed
    }
}

private extension String {
    var trscSearchNonEmpty: String? {
        isEmpty ? nil : self
    }
}
