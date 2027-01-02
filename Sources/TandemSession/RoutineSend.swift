import Foundation
import TandemCore

/// What a card says about a message, and whether two messages read the same.
enum RoutineSend {
    // Whether the address on the screen is another name than the proposed one, for the card.
    // A named thread can stand for its own editor.
    static func conflicts(_ message:ToolBridge.Message, with name:String) -> Bool {
        guard message.destinationReliable, !message.destination.isEmpty, !name.isEmpty else { return false }
        if message.assistant, let title = message.editor?.title,
           title.caseInsensitiveCompare(name) == .orderedSame { return false }
        return message.destination.caseInsensitiveCompare(name) != .orderedSame
    }

    static func summary(destination:String, text:String, control:String? = nil,
                        field:String? = nil, files:[String] = []) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator:" ")
        let sample = line.count <= 76 ? line : String(line.prefix(72)) + "…"
        // Spaces around a name are for the field. The declared recipient keeps them.
        let name = destination.trimmingCharacters(in:.whitespacesAndNewlines)
        let title = name.isEmpty ? nil : "Send to " + name
        return ([title,control,field].compactMap { $0 } + files + [sample])
            .filter { !$0.isEmpty }.joined(separator:"\n")
    }

    // Preserve all content, including signatures, addresses, numbers and
    // paragraph boundaries. Only normalize typographic presentation.
    private static func presentation(_ value:String) -> String {
        var text = value.replacingOccurrences(of:"\r\n",with:"\n")
            .replacingOccurrences(of:"\r",with:"\n")
            .replacingOccurrences(of:"’",with:"'")
            .replacingOccurrences(of:"‘",with:"'")
            .replacingOccurrences(of:"“",with:"\"")
            .replacingOccurrences(of:"”",with:"\"")
            .replacingOccurrences(of:"\u{00a0}",with:" ")
        while text.last?.isNewline == true { text.removeLast() }
        return text
    }

    private static func withoutFinalPeriod(_ text:String) -> String {
        text.last == "." || text.last == "。" ? String(text.dropLast()) : text
    }

    static func comparisonPayload(_ value:String) -> String {
        let text = presentation(value).lowercased().split(whereSeparator: \.isWhitespace).joined(separator:" ")
        return withoutFinalPeriod(text)
    }
}
