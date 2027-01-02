import Foundation

@MainActor
public protocol SessionLog {
    func write(_ direction: String, _ event: Object)
    func safe(_ text: String) -> String
}

@MainActor
public final class EventLog: SessionLog {
    private let file: FileHandle
    private let secret: String
    public init(url: URL, secret: String) throws {
        self.secret = secret
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        file = try FileHandle(forWritingTo: url)
    }

    public func safe(_ text: String) -> String {
        text.replacingOccurrences(of: secret, with: "[redacted]")
            .replacingOccurrences(of: #"(?<![A-Za-z0-9])sk-[\w*-]{8,}"#, with: "[redacted]", options: .regularExpression)
    }

    static func scrub(_ value: Any, field: String = "", media: Bool = false) -> Any {
        if let data = value as? Data { return ["bytes": data.count] }
        if let dict = value as? Object {
            let kind = dict["type"] as? String ?? ""
            // A rebuilt conversation repeats the session. The log keeps its size only.
            if let parts = dict["content"] as? [Object],
               (parts.first?["text"] as? String)?.hasPrefix(Conversation.mark) == true {
                var clean = dict
                clean["content"] = ["parts":parts.count,
                                    "bytes":parts.reduce(0) { $0 + (($1["text"] as? String)?.utf8.count ?? 0) }]
                return clean
            }
            let isMedia = media || kind.contains("audio") || kind.contains("image")
            var clean = Object()
            for (key, val) in dict {
                let nested = isMedia || ["audio", "image", "screenshot"].contains(key)
                clean[key] = scrub(val, field: key, media: nested)
            }
            return clean
        }
        if let list = value as? [Any] { return list.map { scrub($0, field: field, media: media) } }
        if let string = value as? String {
            if ["typed_text","card_showed"].contains(field) { return ["characters": string.count] }
            // A frame note travels as JSON inside the event's text.
            if string.contains("\"typed_text\"") || string.contains("\"card_showed\"") {
                guard let note = try? JSONSerialization.jsonObject(with: Data(string.utf8)) as? Object,
                      let clean = try? JSONSerialization.data(withJSONObject: scrub(note))
                else { return ["bytes": string.utf8.count] }
                return String(decoding: clean, as: UTF8.self)
            }
            if field == "sdp" { return ["bytes": string.utf8.count] }
            if ["image_url", "screenshot", "image", "audio"].contains(field) ||
                (media && ["delta", "data", "bytes", "base64"].contains(field)) ||
                string.contains("data:image/") || string.contains("data:audio/") {
                let encoded = String(string.split(separator: ",", maxSplits: 1).last ?? "")
                return ["bytes": Data(base64Encoded: encoded)?.count ?? string.utf8.count]
            }
        }
        return value
    }

    public func write(_ direction: String, _ event: Object) {
        let row: Object = ["at": Date().timeIntervalSince1970, "uptime": ProcessInfo.processInfo.systemUptime,
                           "direction": direction, "event": Self.scrub(event)]
        do {
            let json = try JSONSerialization.data(withJSONObject: row, options: [.withoutEscapingSlashes])
            try file.write(contentsOf: Data((safe(String(decoding: json, as: UTF8.self)) + "\n").utf8))
        } catch {
            // No further unlogged traffic or actions on disk failure.
            FileHandle.standardError.write(Data("Event log write failed\n".utf8))
            exit(1)
        }
    }
}
