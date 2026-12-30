import Foundation
import TandemCore

/// Terra interprets the instruction. Validate its evidence against this turn and the live editor.
enum RoutineSend {
    // An auxiliary form field may share the message prefix. Bind single-line
    // edits to the addressed recipient, even if the app rebuilds the field.
    struct BodyEdits {
        private var multiline = false
        private var recipients = Set<String>()
        mutating func record(_ recipient:String?) {
            guard let recipient else { multiline = true; return }
            recipients.insert(recipient.lowercased())
        }
        func includes(_ recipient:String) -> Bool {
            multiline || recipients.contains(recipient.lowercased())
        }
    }

    static func ordinary(_ message:ToolBridge.Message) -> Bool {
        let text = message.text
        return !text.isEmpty && (2...60).contains(message.destination.count)
            && !text.hasSuffix("\n") && !text.hasSuffix("\r") && !message.destination.contains(where:\.isNewline)
            && !sensitive(text)

    }

    private static func sensitive(_ value: String) -> Bool {
        // Explicit review is a model decision. Independently hold credential
        // markers even if a proposal is misclassified as routine.
        value.range(of:#"(?i)\b(password|passcode|ssn|private key|api key)\b|密码|验证码|sk-[\w*-]{8,}"#,options:.regularExpression) != nil
    }

    static func codexPreview(_ message: ToolBridge.Message) -> String? {
        guard message.assistant, message.destination == "Codex", message.attachments.isEmpty, !sensitive(message.text),
              !message.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !message.text.unicodeScalars.contains(where:{ $0.properties.isBidiControl })
        else { return nil }
        return summary(destination:message.destination,text:message.text)
    }

    static func summary(destination: String, text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator:" ")
        let sample = line.count <= 76 ? line : String(line.prefix(72)) + "…"
        return "Send to \(destination)\n\(sample)"
    }

    // Inspect one complete identifier. A dot inside a name, URL or mailbox
    // is data, including when the proposed destination is only a suffix.
    static func mentions(_ name:String, in request:String) -> Bool {
        guard !name.isEmpty, let range = request.range(of:name,options:.caseInsensitive) else { return false }
        let before = request[..<range.lowerBound], after = request[range.upperBound...]
        func boundary(_ c:Character) -> Bool { c.isWhitespace || ",:，：;；—–“”\"。!?".contains(c) }
        if let c = before.last, !boundary(c) { return false }
        if after.first == "." { return after.dropFirst().first?.isWhitespace ?? true }
        return after.first.map(boundary) ?? true
    }

    // Compare a spoken payload without changing address or numeric boundaries.
    // Punctuation between words may differ between ASR and the typed draft.
    private static func tokens(_ text:String) -> [String] {
        let chars = Array(text.lowercased())
        var words = [String](), word = ""
        for (i,c) in chars.enumerated() {
            let numeric = ".,:".contains(c) && i+1 < chars.count && chars[i+1].isNumber
            if !numeric && (c.isWhitespace || "。、，,.!！?？:：—–“”\";；".contains(c)) {
                if !word.isEmpty { words.append(word); word = "" }
            } else { word.append(c) }
        }
        if !word.isEmpty { words.append(word) }
        return words
    }

    static func matches(_ body:String, _ draft:String, spoken:Bool) -> Bool {
        !body.isEmpty && (body == draft || (spoken && !tokens(body).isEmpty && tokens(body) == tokens(draft)))
    }

    static func addressed(_ intent:Act.SendIntent, request:String, message:ToolBridge.Message,
                          spoken:Bool, sameWindow:Bool) -> Bool {
        guard !message.assistant, message.attachments.isEmpty, ordinary(message),
              !intent.window_only || sameWindow, intent.recipient == message.destination,
              mentions(intent.recipient,in:request), let body = intent.body,
              matches(body,message.text,spoken:spoken),
              ![request,body,message.text].contains(where:{ $0.unicodeScalars.contains(where:{ $0.properties.isBidiControl }) })
        else { return false }
        // A shared prefix (3 vs 3:15) is never the complete payload.
        // Accept a complete quoted span or the final words of the request.
        if request.contains("“" + body + "”") || request.contains("\"" + body + "\"") { return true }
        if spoken {
            if let end = body.last, ".!?。！？".contains(end), let match = request.range(of:body,options:.caseInsensitive),
               request[match.upperBound...].first?.isWhitespace == true,
               request[..<match.lowerBound].last?.isWhitespace == true { return true }
            let payload = tokens(body)
            return !payload.isEmpty && tokens(request).suffix(payload.count).elementsEqual(payload)
        }
        guard request.hasSuffix(body), let prior = request.dropLast(body.count).last else { return false }
        return prior.isWhitespace || ":：,，".contains(prior)
    }

    // A thread title is an alias only inside the exact editor we wrote.
    static func assistantRecipient(_ name:String, editor:DesktopSafety.EditorIdentity?) -> Bool {
        name == "Codex" || (!name.isEmpty && name == editor?.title)
    }

    static func preview(_ intent:Act.SendIntent?, request:String, message:ToolBridge.Message,
                        spoken:Bool = false, sameWindow:Bool = false, composed:Bool = false,
                        resuming:Bool = false) -> String? {
        guard let intent, intent.authority == .ordinary, !intent.window_only || sameWindow else { return nil }
        if message.assistant {
            guard composed, assistantRecipient(intent.recipient,editor:message.editor),
                  !sensitive(request) else { return nil }
            // The live editor identifies the assistant. A literal message
            // proposal also carries a body and must agree with the full draft.
            switch intent.kind {
            case .assistant: break
            case .repeatSend where !resuming: break
            case .message where message.editor != nil && DesktopSafety.matchesAssistantText(message.text,intent.body): break
            default: return nil
            }
            if resuming || intent.kind == .message {
                guard let action = intent.action, !tokens(action).isEmpty,
                      tokens(request).contains(tokens(action)) else { return nil }
            }
            if resuming {
                guard sameWindow, message.editor != nil else { return nil }
            } else if !mentions(message.destination,in:request) { return nil }
            return codexPreview(message)
        }
        // Require the model to cite action words outside the recipient and
        // payload. The vocabulary and meaning belong to the model.
        guard intent.kind == .message, let action = intent.action, !action.isEmpty,
              let to = request.range(of:intent.recipient,options:.caseInsensitive),
              !tokens(action).isEmpty, tokens(String(request[..<to.lowerBound])).contains(tokens(action)),
              addressed(intent,request:request,message:message,spoken:spoken,sameWindow:sameWindow)
        else { return nil }
        return summary(destination:message.destination,text:message.text)
    }

    static func prepared(_ intent:Act.SendIntent?, request:String, message:ToolBridge.Message,
                         sameWindow:Bool, edited:Bool, attached:String?) -> String? {
        guard let intent, intent.authority == .ordinary, intent.kind == .attachment, intent.recipient == message.destination,
              sameWindow, !edited, !message.assistant, ordinary(message),
              let file = attached, !file.isEmpty, !file.contains("/"), !file.contains(where:\.isNewline),
              !sensitive(file), !sensitive(request), mentions(message.destination,in:request), mentions(file,in:request),
              message.attachments.count == 1, let label = message.attachments.first,
              ![request,message.destination,message.text,file].contains(where:{ $0.unicodeScalars.contains(where:{ $0.properties.isBidiControl }) })
        else { return nil }
        // Accessibility exposes the filename followed by an optional size.
        let name = NSRegularExpression.escapedPattern(for:file)
        guard label.range(of:#"(?i)^attached\s+"# + name + #"(?:\s+·\s+\d+(?:\.\d+)?\s*[KMGT]?B)?$"#,
                          options:.regularExpression) != nil else { return nil }
        return summary(destination:message.destination,text:file + " · " + message.text)
    }

    // Zero alone never waives the timer. The model must cite a distinct
    // written clause outside the exact recipient and body.
    static func hasWaiver(_ intent:Act.SendIntent?, request:String) -> Bool {
        guard let intent, intent.kind == .message, let body = intent.body,
              let clause = intent.skip_wait?.trimmingCharacters(in:.whitespacesAndNewlines),
              clause.split(whereSeparator:\.isWhitespace).count >= 2,
              let range = request.range(of:clause), range.lowerBound == request.startIndex,
              !clause.contains(intent.recipient), !body.contains(clause)
        else { return false }
        let rest = String(request[range.upperBound...])
        guard let end = clause.last, ".!。！".contains(end) || rest.first?.isNewline == true,
              let start = rest.range(of:intent.recipient),
              !rest[..<start.lowerBound].trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return false }
        return mentions(intent.recipient,in:rest) && rest.hasSuffix(body)
    }
}
