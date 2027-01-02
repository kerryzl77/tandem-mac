import Foundation

public enum ScratchpadAnchor: String, Sendable {
    case automatic, center, topLeft, topRight, bottomLeft, bottomRight, custom
}

public struct ScratchpadCard: Equatable, Sendable {
    public let id: String
    public let text: String
    public let anchor: ScratchpadAnchor

    public init(id: String, text: String, anchor: ScratchpadAnchor) {
        self.id = id
        self.text = text
        self.anchor = anchor
    }
}

public enum ScratchpadCommand: Equatable, Sendable {
    case status
    case add(id: String, text: String, anchor: ScratchpadAnchor)
    case replace(id: String, text: String)
    case move(id: String, anchor: ScratchpadAnchor)
    case dismiss(id: String)
    case clear
}

extension ScratchpadCard {
    var descriptor: [String:Any] { ["id":id,"anchor":anchor.rawValue] }
}

// The panel owns visibility, text and placement. Retain only ID allocation and
// watch ownership in the session, including the ID of a manually closed card.
@MainActor struct Scratchpad {
    private var serial = 0
    private var watched = [String:String?]()     // Each watch's note. nil: the user reworded it, and it is the user's.
    private typealias Fields = [String:Any]
    private static let id: Fields = ["type":"string"]
    private static let anchor: Fields = ["type":"string","enum":["automatic","center","topLeft","topRight","bottomLeft","bottomRight"]]
    static let showTool: [String:Any] = [
        "type":"function","name":"show_text",
        "description":"Show plain text on a persistent card without opening a document. Add with optional anchor to keep other cards. Replace by id to edit in place when space permits. In the user's turn, text alone updates the sole card, or creates one if there is none or only a watch's. Change a watch's card by its id. A watch check can pin a note too, also when the user did not ask for one. It has one card of its own, which later checks update, and no other card changes. Replies and task progress appear in the Tandem panel without a card.",
        "parameters":["type":"object","required":["text"],"additionalProperties":false,
            "properties":["text":["type":"string","maxLength":4096] as Fields,
                          "op":["type":"string","enum":["add","replace"]] as Fields,
                          "id":id,"anchor":anchor] as Fields] as Fields
    ]
    static let controlTool: [String:Any] = [
        "type":"function","name":"pinned_text",
        "description":"Status lists visible cards. Give an id to inspect that card's text. Move requires id and anchor. Dismiss removes one card by id (optional for a sole card). Clear removes all cards.",
        "parameters":["type":"object","required":["op"],"additionalProperties":false,
            "properties":["id":id,"anchor":anchor,
                          "op":["type":"string","enum":["status","move","dismiss","clear"]] as Fields] as Fields] as Fields
    ]

    mutating func handle(_ name: String, _ json: String, watches: [TaskBoard.Item]?,
                         panel: (ScratchpadCommand) -> [ScratchpadCard]?, safe: (String) -> String) -> [String:Any] {
        guard let before = panel(.status),
              let fields = try? JSONSerialization.jsonObject(with:Data(json.utf8)) as? Fields else {
            return ["status":"failed"]
        }
        let failed: Fields = ["status":"failed","reason":"No visible card matches this operation and id.",
                              "cards":before.map(\.descriptor)]
        let id = fields["id"] as? String
        let op = fields["op"] as? String
        let anchor = (fields["anchor"] as? String).flatMap(ScratchpadAnchor.init)
        guard fields["id"] == nil || id != nil, fields["op"] == nil || op != nil,
              fields["anchor"] == nil || (anchor != nil && anchor != .custom) else { return failed }
        let sole = before.count == 1 ? before[0].id : nil
        let command: ScratchpadCommand
        if name == "show_text" {
            guard fields.keys.allSatisfy(["op","text","anchor","id"].contains),
                  let text = fields["text"] as? String, text.count <= 4096,
                  !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, safe(text) == text else { return failed }
            var target = id
            if let watches {
                let own = watches.compactMap { watched[$0.id] }
                if own.isEmpty { guard id == nil else { return failed } } else {
                    let cards = before.map(\.id).filter { card in own.contains(card) }
                    func ended(_ reason: String) -> Fields { ["status":"failed","reason":reason,"cards":before.map(\.descriptor)] }
                    if cards.isEmpty {
                        return ended(own.contains { $0 != nil } ? "This watch's card was closed." : "The user changed this watch's card, and it is the user's now.")
                    }
                    guard id == nil || cards.contains(id!) else { return failed }
                    guard id != nil || Set(own).count == 1 else { return ended("The watches in this check have several cards. The call names none.") }
                    // Without an id only the note of exactly these watches is meant. Beside any other, the text is a new one.
                    if id == nil, Set(watched.filter { $0.value == cards[0] }.keys) == Set(watches.map(\.id)) { target = cards[0] }
                }
            } else if op == nil, id == nil, !before.allSatisfy({ watched.values.contains($0.id) }) {
                // A watch's note changes by its id. Beside nothing but those, a text is a new note.
                guard let sole else { return failed }
                target = sole
            }
            if let target {
                guard op == nil || op == "replace", anchor == nil,
                      before.contains(where:{ $0.id == target }) else { return failed }
                command = .replace(id:target,text:text)
            } else {
                guard op == nil || op == "add" else { return failed.merging(["reason":"The call names no card."]) { $1 } }
                serial += 1
                command = .add(id:"c\(serial)",text:text,anchor:anchor ?? .automatic)
            }
        } else {
            guard fields.keys.allSatisfy(["op","id","anchor"].contains),
                  id == nil || before.contains(where:{ $0.id == id }) else { return failed }
            switch op {
            case "status" where anchor == nil:
                var result: Fields = ["status":"ok","displayed":!before.isEmpty,"cards":before.map(\.descriptor)]
                if let card = before.first(where:{ $0.id == id }) { result["text"] = safe(card.text) }
                return result
            case "move":
                guard let id, let anchor else { return failed }
                command = .move(id:id,anchor:anchor)
            case "dismiss" where anchor == nil:
                if before.isEmpty { return ["status":"ok","displayed":false,"cards":[]] }
                guard let target = id ?? sole else { return failed }
                command = .dismiss(id:target)
            case "clear" where id == nil && anchor == nil: command = .clear
            default: return failed
            }
        }
        guard let after = panel(command) else { return ["status":"failed"] }
        let success: Bool
        var result: Fields = ["cards":after.map(\.descriptor),"displayed":!after.isEmpty]
        switch command {
        case .add(let key,let text,_), .replace(let key,let text):
            success = after.contains { $0.id == key && $0.text == text && (anchor == nil || anchor == .automatic || anchor == $0.anchor) }
            if success {
                result["id"] = key
                if let watches {
                    // A new note goes to the watches that had none, or to all if it stands beside one they share with others.
                    if case .add = command {
                        let new = watches.filter { !watched.keys.contains($0.id) }
                        for item in new.isEmpty ? watches : new { watched.updateValue(key,forKey:item.id) }
                    }
                } else {
                    // A manual edit ends the automatic updates.
                    for (task,note) in watched where note == key { watched.updateValue(nil,forKey:task) }
                }
            }
        case .move(let key,let place):
            success = after.contains { $0.id == key && (place == .automatic || $0.anchor == place) }
        case .dismiss(let key): success = !after.contains { $0.id == key }
        case .clear: success = after.isEmpty
        case .status: success = true
        }
        result["status"] = success ? "ok" : "failed"
        return result
    }
}
