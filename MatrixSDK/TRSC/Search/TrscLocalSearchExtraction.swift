//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

extension TrscIndexableEvent {
    static func redactionTarget(from event: MXEvent) -> String? {
        let clear = event.clear ?? event
        guard clear.eventType == .roomRedaction else { return nil }
        return event.redacts ?? clear.redacts
    }

    init?(event: MXEvent) {
        let clear = event.clear ?? event
        guard !event.isRedactedEvent(), clear.eventType == .roomMessage,
              let eventId = event.eventId, let roomId = event.roomId,
              let content = clear.content,
              let originServerTs = event.trscSearchServerTimestamp else { return nil }

        let effective = (content["m.new_content"] as? [String: Any]) ?? content
        guard let msgType = effective["msgtype"] as? String,
              TrscLocalSearchTypes.indexedMsgTypes.contains(msgType),
              !TrscSearchViewOnce.isMarked(content),
              !TrscSearchViewOnce.isMarked(effective) else { return nil }

        let isMedia = TrscLocalSearchTypes.mediaMsgTypes.contains(msgType)
        let isAttachment = isMedia || msgType == kMXMessageTypeFile || msgType == kMXMessageTypeAudio
        let fileName = isAttachment
            ? (effective["filename"] as? String ?? effective["body"] as? String)
            : nil
        let caption = isAttachment
            ? TrscMediaCaption.caption(body: effective["body"] as? String, filename: effective["filename"] as? String)
                .flatMap { TrscIndexableText.caption($0) }
                .flatMap { $0 == fileName ? nil : $0 }
            : nil
        let body = isAttachment
            ? [caption, fileName].compactMap { $0 }.joined(separator: " ")
            : TrscIndexableText.of(content: effective, body: effective["body"] as? String ?? "")

        let info = effective["info"] as? [String: Any]
        let byteSize = (info?["size"] as? NSNumber)?.int64Value
        let audio = effective["org.matrix.msc1767.audio"] as? [String: Any]
        let durationMs = (audio?["duration"] as? NSNumber)?.int64Value
            ?? (info?["duration"] as? NSNumber)?.int64Value
        let isVoiceAudio = Self.isVoiceAudio(msgType: msgType, content: effective)
        let mime = info?["mimetype"] as? String
        let isAudioContent = Self.isAudioContent(msgType: msgType, mime: mime, fileName: fileName)
        let attachmentUrl = (effective["url"] as? String)
            ?? ((effective["file"] as? [String: Any])?["url"] as? String)

        var replaces: String?
        if let relates = content["m.relates_to"] as? [String: Any],
           relates["rel_type"] as? String == MXEventRelationTypeReplace {
            replaces = relates["event_id"] as? String
        }

        self.init(
            eventId: eventId,
            roomId: roomId,
            originServerTs: Int64(exactly: originServerTs) ?? 0,
            senderId: event.sender ?? "",
            msgType: msgType,
            body: body,
            mediaUrl: isMedia ? (effective["url"] as? String) : nil,
            fileName: fileName,
            replacesEventId: replaces,
            expiresAtMs: TrscSearchRetention.localDeadlineMs(of: event).map { Int64(clamping: $0) },
            byteSize: byteSize,
            durationMs: durationMs,
            isVoiceAudio: isVoiceAudio,
            isAudioContent: isAudioContent,
            attachmentUrl: attachmentUrl,
            mimeType: mime
        )
    }

    static func isVoiceAudio(msgType: String, content: [String: Any]) -> Bool {
        guard msgType == kMXMessageTypeAudio else { return false }
        return content["org.matrix.msc3245.voice"] != nil || (content["voice"] as? Bool == true)
    }

    static func isAudioContent(msgType: String, mime: String?, fileName: String?) -> Bool {
        msgType == kMXMessageTypeAudio
            || (msgType == kMXMessageTypeFile && isAudio(mime: mime, fileName: fileName))
    }

    private static func isAudio(mime: String?, fileName: String?) -> Bool {
        let mime = mime?.lowercased()
        let ext = fileName.map { ($0 as NSString).pathExtension.lowercased() }
#if canImport(UniformTypeIdentifiers)
        if #available(iOS 14.0, macOS 11.0, *) {
            if let mime, let type = UTType(mimeType: mime), type.conforms(to: .audio) { return true }
            if let ext, !ext.isEmpty, let type = UTType(filenameExtension: ext), type.conforms(to: .audio) { return true }
        }
#endif
        if let mime, mime.hasPrefix("audio/") { return true }
        let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "wav", "ogg", "oga", "opus", "flac", "aiff", "aif", "wma", "amr"]
        return ext.map(audioExtensions.contains) ?? false
    }
}

private extension MXEvent {
    var trscSearchServerTimestamp: UInt64? {
        guard originServerTs != 0, originServerTs != kMXUndefinedTimestamp else { return nil }
        return originServerTs
    }
}
