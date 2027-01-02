import Foundation

/// Everything said and done in this session, in order. A new connection has no memory of the
/// old one, so it is given all of this. It lives in memory only and ends with the session.
@MainActor package final class Conversation {
    package struct Action {
        let id, name: String
        var arguments: String
        var result: String?     // What the model was sent.
        var ran: String?        // What this Mac recorded, known even if no result was sent.
        var started = false     // Its execution began.
        var hidden = false      // It typed into a password field.
        var idle = false        // It ended before its first command, and no input went out.
    }
    package enum Item {
        case user(String, spoken: Bool)
        case begun(String)      // What a spoken request had been when something happened. Its whole text follows later.
        case assistant(String)
        case voice(String, backed: Bool)
        case action(Action)
        case event(String)
        case card(String, call: String?)
    }
    package struct Line: Equatable, Sendable {
        package var text: String
        package var request = false
        package init(_ text: String, request: Bool = false) { self.text = text; self.request = request }
    }

    package private(set) var items = [Item]()
    package init() {}

    // MARK: Recording

    package func user(_ text: String) { first = nil; later = nil; if !text.isEmpty { items.append(.user(text,spoken:false)) } }
    // The words of one spoken request arrive in pieces. Each call carries all of them so far.
    package func heard(_ words: String, new: Bool) {
        defer { first = nil; later = nil }
        let item = Item.user(words,spoken:true)
        guard !new, let index = lastSpoken else { return items.insert(item,at:min(first ?? items.count,items.count)) }
        if let later, later.at > index {
            // Said after what this request already led to, so its whole text stands after that.
            items[index] = .begun(later.had)
            items.insert(item,at:min(later.at,items.count))
        } else if let start = items[..<index].lastIndex(where:{ if case .begun(words) = $0 { true } else { false } }) {
            // The later words were a request of their own after all.
            items[start] = item
            items.remove(at:index)
        } else { items[index] = item }
    }
    private var lastSpoken: Int? { items.lastIndex { if case .user(_,true) = $0 { true } else { false } } }
    // Where the words arrived that are recorded next. A running action delays their record.
    private var first: Int?, later: (at: Int, had: String)?
    /// A word has arrived. `had`: the request so far, without it.
    package func saying(after had: String) {
        if first == nil { first = items.count }
        guard later == nil, !had.isEmpty, let index = lastSpoken else { return }
        if items[(index + 1)...].contains(where:matters) { later = (items.count,had) }
    }
    package func assistant(_ text: String) { if !text.isEmpty { items.append(.assistant(text)) } }
    package func voice(_ text: String, backed: Bool) {
        if case .voice(let old,_)? = items.last, text.hasPrefix(old) { items.removeLast() }
        items.append(.voice(text,backed:backed))
    }
    package func event(_ text: String) { items.append(.event(text)) }

    /// The card that asked about this call.
    package func card(_ text: String, call: String?) { items.append(.card(text,call:call)) }

    package func called(_ call: Call) {
        guard index(of:call.id) == nil else { return }
        items.append(.action(Action(id:call.id,name:call.name,arguments:call.arguments)))
    }
    /// A tool result, taken from the event that carries it to the model.
    package func sent(_ event: Object) {
        guard let item = event["item"] as? Object, item["type"] as? String == "function_call_output",
              let id = item["call_id"] as? String, let index = index(of:id) else { return }
        let text = item["output"] as? String ?? (item["output"] as? [Object])?.first?["text"] as? String
        change(index) { $0.result = text }
    }
    package func started(_ id: String?, hidden: Bool) {
        guard let id, let index = index(of:id) else { return }
        change(index) { $0.started = true; $0.hidden = hidden }
    }
    /// The call that was executing returned from the executor. A call that waited behind it is another one.
    /// `hidden` marks text typed into a password field.
    package func ran(_ id: String?, _ statuses: [String], posted: Int?, hidden: Bool) {
        guard let id, let index = index(of:id) else {
            // The call is not known. Every act without a result could be the one with the password.
            if hidden { for index in items.indices { change(index) { if $0.name == "act", $0.result == nil, $0.ran == nil { $0.hidden = true } } } }
            return
        }
        change(index) {
            $0.ran = statuses.joined(separator:", ") + (posted.map { ". Characters typed: \($0)" } ?? "")
            $0.hidden = $0.hidden || hidden
        }
    }
    /// No command of this call ran and no input went out.
    package func didNothing(_ id: String?) {
        if let id, let index = index(of:id) { change(index) { $0.idle = true } }
    }
    private func index(of id: String) -> Int? {
        items.lastIndex { if case .action(let a) = $0 { a.id == id } else { false } }
    }
    private func change(_ index: Int, _ edit: (inout Action) -> Void) {
        guard case .action(var action) = items[index] else { return }
        edit(&action)
        items[index] = .action(action)
    }

    // MARK: Telling

    /// One text per item, in order. `unsent` are typed requests that go out again as messages
    /// of their own, so they are not told here as well.
    /// `secure`: a password field has the keyboard now, so an act still running may be typing into it.
    /// `only`: tell these items and no others. A password is left out wherever in the session it was typed.
    package func lines(unsent: [String] = [], secure: Bool = false, only: Set<Int>? = nil) -> [Line] {
        var kept = items, end = kept.count
        for request in unsent.reversed() {
            guard let last = kept[..<end].lastIndex(where:{
                if case .user(request,false) = $0 { true } else { false }
            }) else { continue }
            kept.remove(at:last)
            end = last
        }
        func hides(_ action: Action) -> Bool {
            action.hidden || (secure && action.started && action.ran == nil && action.result == nil)
        }
        var secrets = Set<String>(), withheld = Set<String>()
        for case .action(let action) in items where hides(action) { secrets.formUnion(Self.texts(action.arguments)) }
        for case .action(let action) in items where hides(action) || Self.repeats(action,secrets) { withheld.insert(action.id) }
        return kept.enumerated().filter { only?.contains($0.offset) != false }.compactMap { _, item in
            switch item {
            case .user(let text,_): Line(text,request:true)
            case .begun(let text): Line("The user had said by then: “\(text)” The request went on later.")
            case .assistant(let text): Line("Assistant: " + text)
            case .voice(let text,let backed): Line((backed ? "Voice reply: " : "Voice reply, with no desktop work behind it: ") + text)
            case .event(let text): Line(text)
            case .card(let text,let call):
                Line("A card was shown to the user" + (call.map(withheld.contains) == true ? ". It showed text for a password field, left out here." : ": " + text))
            case .action(let action): action.name == "look" ? nil : Line(Self.describe(action,hidden:hides(action),secrets:secrets))
            }
        }
    }

    // MARK: What became of a request

    // The one place that says what became of a request: what ran and with what result, what was answered, and how it
    // ended. Every text that repeats a request takes it from here, in full or in short. Empty: nothing of it ran and
    // nothing ended it.
    package static let ranSince = "What ran, was answered or was stopped since the request began, in order:"
    private static let stopped = "The user pressed Stop. The request ended."
    private static let silent = "The response ended without an answer."
    /// Before what Tandem recorded of a card: how it ended, and whether its action ran, did not run or is unknown.
    package static let record = "Tandem's record: "
    package func stop() { event(Self.stopped) }
    /// A finished response closed the newest request and said nothing.
    package func endedInSilence() {
        guard let range = span(), !items[range].contains(where:{ if case .event(Self.silent) = $0 { true } else { false } }) else { return }
        event(Self.silent)
    }
    // From the start of the newest request, or of the newest one with these words, to the end of what is known.
    private func span(_ request: String? = nil) -> Range<Int>? {
        func user(_ item: Item) -> Bool { if case .user = item { true } else { false } }
        func same(_ item: Item) -> Bool {
            guard let request else { return user(item) }
            return switch item {
            case .user(let text,_), .begun(let text): text.trimmingCharacters(in:.whitespacesAndNewlines) == request.trimmingCharacters(in:.whitespacesAndNewlines)
            default: false
            }
        }
        guard var whole = items.lastIndex(where:same) else { return nil }
        if case .begun = items[whole] { whole = items[whole...].firstIndex(where:user) ?? whole }
        let earlier = items[..<whole].lastIndex(where:user) ?? -1
        let start = items[(earlier + 1)..<whole].firstIndex { if case .begun = $0 { true } else { false } } ?? whole
        // An earlier request ends where the next one begins.
        let end = request == nil ? nil : items[(whole + 1)...].firstIndex(where:user)
        return (start + 1)..<(end ?? items.count)
    }
    // What a request had been when something happened, if words followed.
    private func had(before start: Int) -> String? {
        if start > 0, case .begun(let had) = items[start - 1] { had.trimmingCharacters(in:.whitespacesAndNewlines) } else { nil }
    }
    private func matters(_ item: Item) -> Bool {
        switch item {
        case .assistant, .voice(_,true), .event(Self.stopped), .event(Self.silent): true
        case .event(let text): text.hasPrefix(Self.record)
        case .action(let action): action.name == "stop" || Self.acted(action)
        default: false
        }
    }
    // What the user added at this place to a request that had begun before.
    private func rest(at index: Int, from start: Int) -> String? {
        guard case .user(let whole,true) = items[index], let first = had(before:start) else { return nil }
        let words = whole.trimmingCharacters(in:.whitespacesAndNewlines)
        guard words.hasPrefix(first), words.count > first.count else { return nil }
        return words.dropFirst(first.count).trimmingCharacters(in:.whitespacesAndNewlines)
    }
    private static func acted(_ action: Action) -> Bool { action.name == "act" && (action.started || action.ran != nil || results(action).contains { $0 != "skipped" }) }
    private static func results(_ action: Action) -> [String] {
        guard let result = action.result, let fields = (try? JSONSerialization.jsonObject(with:Data(result.utf8))) as? Object else { return [] }
        return (fields["results"] as? [Object] ?? []).compactMap { $0["status"] as? String }
    }
    package func outcome() -> [String] {
        guard let range = span() else { return [] }
        guard range.contains(where:{ matters(items[$0]) }) else { return [] }
        // Words said after something had happened stand after it.
        return [Self.ranSince] + (had(before:range.lowerBound).map { ["First the user said: “\($0)”"] } ?? []) + range.compactMap { index in
            rest(at:index,from:range.lowerBound).map { "After that the user said: “\($0)”" }
                ?? (matters(items[index]) ? lines(only:[index]).first?.text : nil)
        }
    }
    /// The same in a sentence or two, where the actions themselves are told elsewhere.
    /// `request`: an earlier one, up to the request after it. `open`: it is known to have no answer yet, so an
    /// answer to its start, or to the request before it, does not end it here.
    package func outcomeInShort(of request: String? = nil, open: Bool = false) -> String {
        guard let range = span(request) else { return "" }
        var ran = [String](), end = "", later = ""
        // An action on a card has the card's own record, and that alone says what came of it. The record can come
        // after the next words. It still belongs to the request the card was shown in. Without one the action speaks for itself.
        var shown: (call: String?, open: Bool) = (nil,false), recorded = Set<String>(), own = Set<Int>()
        for index in range {
            if case .card(_,let call) = items[index] { shown = (call,true) }
            if case .event(let text) = items[index], text.hasPrefix(Self.record), shown.open {
                own.insert(index); shown.open = false
                if let call = shown.call { recorded.insert(call) }
            }
        }
        var late: String?
        if shown.open {
            for item in items[range.upperBound...] {
                if case .card = item { break }
                if case .event(let text) = item, text.hasPrefix(Self.record) { late = String(text.dropFirst(Self.record.count)); break }
            }
            if late != nil, let call = shown.call { recorded.insert(call) }
        }
        for index in range {
            if let words = rest(at:index,from:range.lowerBound), !ran.isEmpty || !end.isEmpty { later = "After that the user said: “\(words)”"; end = ""; continue }
            let item = items[index]
            guard matters(item) else { continue }
            switch item {
            case .action(let action) where recorded.contains(action.id): break
            case .event(let text) where text.hasPrefix(Self.record): if own.contains(index) { ran.append(String(text.dropFirst(Self.record.count))) }
            case .action(let action) where action.name == "act": ran.append(Self.statuses(action))
            case .action: end = open ? "The assistant called stop." : "The assistant stopped it."
            case .voice: break      // Something said on the way. Only a finished response ends a request.
            case .event(Self.stopped): end = "The user stopped it."
            case .event: end = "The response to it ended without an answer."
            default: if !open { end = later.isEmpty ? "That was answered." : "The assistant has answered since." }
            }
        }
        if let late { ran.append(late) }
        let actions = ran.isEmpty ? "" : "Actions for it, by result: " + ran.joined(separator:"; ") + (ran.last?.hasSuffix(".") == true ? "" : ".")
        let start = later.isEmpty ? "" : had(before:range.lowerBound).map { "First the user said: “\($0)”" } ?? ""
        return [start,actions,later,end].filter { !$0.isEmpty }.joined(separator:" ")
    }
    /// The newest request, whole.
    package var newestRequest: String? {
        for case .user(let text,_) in items.reversed() { return text.trimmingCharacters(in:.whitespacesAndNewlines) }
        return nil
    }
    /// Actions that ran or may have run, and changes the assistant made to a record of the app, in the whole session.
    /// A look and a lookup do nothing that a user asks for.
    package var workDone: Int {
        func fields(_ text: String?) -> Object { text.flatMap { (try? JSONSerialization.jsonObject(with:Data($0.utf8))) as? Object } ?? [:] }
        return items.count {
            guard case .action(let action) = $0 else { return false }
            switch action.name {
            case "act": return Self.acted(action) && !action.idle
            case "look", "recall": return false
            case "stop": return true
            default: return fields(action.result)["status"] as? String == "ok" && fields(action.arguments)["op"] as? String != "list"
            }
        }
    }
    private static func statuses(_ action: Action) -> String {
        let all = results(action)
        return all.isEmpty ? action.ran ?? "result unknown" : all.joined(separator:", ")
    }

    // Names and measures of old screenshots, and notes that belonged to the turn they came with.
    // What the user said and did in between has its own place in the conversation.
    private static let perFrame: Set = ["frame_id","width","height","type","call_id","screen_changing","picture_note","pinned_cards",
        "pinned_text_open","takeover","typed_text","checkpoint","next_step","reassess","repeated_action",
        "consecutive_attempts","screen_changed","heard_since_timer","heard_note"]

    // `secrets`: the typed texts of every act that went to a password field. The same text in another
    // act is left out too, also when that act never ran.
    private static func describe(_ action: Action, hidden: Bool, secrets: Set<String>) -> String {
        let masked = hidden || repeats(action,secrets), out = "[text for a password field, left out]"
        var arguments = json(action.arguments) { $0["frame_id"] = nil }
        if masked {
            arguments = json(action.arguments) {
                $0["frame_id"] = nil
                if hidden { $0["send"] = nil }
                $0 = withoutText($0,only:hidden ? nil : secrets) { _ in out }
            }
        }
        let result = action.result.map { json($0) { fields in
            perFrame.forEach { fields[$0] = nil }
            if masked, fields["card_showed"] != nil { fields["card_showed"] = out }
        } }
        return "Action: \(action.name) \(arguments)\nResult: " + (result
            ?? action.ran.map { "none was sent before the connection ended. This Mac recorded: " + $0 }
            ?? (action.name == "act" && !action.started ? "it did not run. 0 inputs were posted." : "none. This Mac has no recorded outcome."))
    }
    // Whole typed texts, and the message the act declares.
    private static func texts(_ arguments: String) -> Set<String> {
        guard let fields = (try? JSONSerialization.jsonObject(with:Data(arguments.utf8))) as? Object else { return [] }
        return typed(fields).union([(fields["send"] as? Object)?["body"] as? String].compactMap { $0 }).subtracting([""])
    }
    private static func typed(_ fields: Object) -> Set<String> {
        Set((fields["commands"] as? [Any])?.compactMap { ($0 as? Object)?["text"] as? String } ?? []).subtracting([""])
    }
    private static func repeats(_ action: Action, _ secrets: Set<String>) -> Bool {
        action.name == "act" && !secrets.isEmpty && !texts(action.arguments).isDisjoint(with:secrets)
    }

    /// The arguments of an act with something else in place of its typed text, wherever they repeat it.
    /// `only`: leave out these texts and no others.
    static func withoutText(_ fields: Object, only: Set<String>? = nil, _ instead: (String) -> Any) -> Object {
        let send = fields["send"] as? Object
        var typed = typed(fields)
        if let only { typed = typed.union([send?["body"] as? String].compactMap { $0 }).intersection(only) }
        func clean(_ value: Any, _ key: String) -> Any {
            if let value = value as? Object { return value.reduce(into:Object()) { $0[$1.key] = clean($1.value,$1.key) } }
            if let value = value as? [Any] { return value.map { clean($0,key) } }
            guard let text = value as? String else { return value }
            if key == "text" { return only == nil || typed.contains(text) ? instead(text) : text }
            if key == "body", send != nil, only == nil { return instead(text) }
            let names = ["do","effect","frame_id"].contains(key)
            return !names && typed.contains { text.contains($0) } ? instead(text) : text
        }
        return clean(fields,"") as? Object ?? [:]
    }
    /// What the log keeps of a call when it arrives. Nobody knows yet where its text goes, so a
    /// count stands for it. The text itself follows with the result.
    static func logged(_ name: String, _ arguments: String) -> Any {
        guard name == "act" else { return arguments }
        guard let fields = (try? JSONSerialization.jsonObject(with:Data(arguments.utf8))) as? Object,
              let data = try? JSONSerialization.data(withJSONObject:withoutText(fields) { ["characters":$0.count] },
                                                     options:[.sortedKeys,.withoutEscapingSlashes]) else { return ["bytes":arguments.utf8.count] }
        return String(decoding:data,as:UTF8.self)
    }

    private static func json(_ text: String, _ edit: (inout Object) -> Void) -> String {
        guard var fields = (try? JSONSerialization.jsonObject(with:Data(text.utf8))) as? Object else { return text }
        edit(&fields)
        guard let data = try? JSONSerialization.data(withJSONObject:fields,options:[.sortedKeys,.withoutEscapingSlashes]) else { return text }
        return String(decoding:data,as:UTF8.self)
    }

    // MARK: Sending

    /// Starts every message of a rebuilt conversation. The log keeps only the size of such a message.
    package nonisolated static let mark = "This is a rebuilt conversation."
    /// The data channel took 245,760-byte screenshots and rejected a 326,040-byte event (M2, C9ACEDEF).
    package nonisolated static let messageBytes = 240_000

    /// Bytes this text takes inside a JSON event.
    package nonisolated static func size(_ text: String) -> Int {
        text.utf8.reduce(0) { $0 + ($1 == 0x22 || $1 == 0x5C ? 2 : $1 < 0x20 ? 6 : 1) }
    }

    /// Splits the parts over as few messages as fit. Nothing is left out.
    package nonisolated static func messages(_ parts: [String], limit: Int = messageBytes, more: String = mark + " Continued.") -> [[String]] {
        var messages = [[String]](), current = [String](), used = 0
        func close() {
            messages.append(current)
            current = [more]
            used = size(current[0]) + envelope
        }
        for part in parts {
            var rest = part[...]
            while true {
                let need = size(String(rest)) + envelope
                if used + need <= limit { current.append(String(rest)); used += need; break }
                // Only a part larger than a whole message is cut, and its other piece comes next.
                if need > limit - continued {
                    var room = limit - used - envelope, end = rest.startIndex
                    while end < rest.endIndex {
                        let bytes = size(String(rest[end]))
                        guard bytes <= room else { break }
                        room -= bytes
                        end = rest.index(after:end)
                    }
                    if end > rest.startIndex { current.append(String(rest[..<end])); rest = rest[end...] }
                }
                close()
            }
        }
        if !current.isEmpty { messages.append(current) }
        return messages
    }
    private nonisolated static let envelope = 40     // {"type":"input_text","text":""},
    private nonisolated static let continued = 200
}
