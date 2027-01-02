import CoreGraphics
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemMemory
@testable import TandemSession

// Owner decision, December 31: no hidden prompt outside Prompt.swift. A note, a tool result and a schema
// say what happened and what the user said. They give no order and no caution.
// Each scenario runs the product and reads what the model was really sent. The facts are checked first,
// then the wording: a note that lost its fact fails as surely as one that gives an order.

// A sentence that starts with a verb addressed to the model, or a phrase that forbids or warns.
// `said`: whole sentences of the user's own, such as "Wait".
func order(in text: String, said: Set<String> = []) -> String? {
    let verbs = ["Answer","Apply","Ask","Call","Check","Continue","Do","Don’t","Don't","Draft","End","Follow","Honor","Include","Inspect",
                 "Keep","Launch","Leave","Look","Never","Obtain","Omit","Only","Propose","Refresh","Repeat","Report","Retry","Stop",
                 "Tell","Treat","Use","Verify","Wait"]
    for sentence in text.components(separatedBy:CharacterSet(charactersIn:".;:\n?!")).map({ $0.trimmingCharacters(in:.whitespaces) }) {
        let first = sentence.prefix { !$0.isWhitespace && $0 != "," }
        if verbs.contains(String(first)), !said.contains(sentence) { return sentence }
    }
    for phrase in ["do not ","don't ","must ","should ","before further","before you","before continuing","automatically","needs a new","carry over",
                   "make sure","be careful"] where text.localizedCaseInsensitiveContains(phrase) {
        return "\(phrase): \(text)"
    }
    return nil
}

private func strings(_ value: Any) -> [String] {
    if let text = value as? String {
        guard text.hasPrefix("{"), let object = try? JSONSerialization.jsonObject(with:Data(text.utf8)) else { return [text] }
        return strings(object)
    }
    if let list = value as? [Any] { return list.flatMap(strings) }
    if let object = value as? Object { return object.filter { $0.key != "image_url" }.values.flatMap(strings) }
    return []
}

extension Talk {
    // Every string of every item the app sent the model, over all connections.
    fileprivate var notes: [String] {
        lines.flatMap(\.sent).compactMap { $0["item"] as? Object }.flatMap { strings($0["content"] ?? $0["output"] ?? "") }
    }
    fileprivate func neutral(_ facts: String..., said: Set<String> = [], at line: SourceLocation = #_sourceLocation) {
        let notes = notes, all = notes.joined(separator:"\n")
        #expect(!notes.isEmpty,sourceLocation:line)
        for fact in facts { #expect(all.contains(fact),"\(fact)",sourceLocation:line) }
        for note in Set(notes) { #expect(order(in:note,said:said) == nil,"\(order(in:note,said:said) ?? "")",sourceLocation:line) }
    }
}

@Test func theDetectorSeesAnOrderAndPassesAFact() {
    // Earlier texts and their replacements.
    for old in ["The user stopped this request. Do not resume it.","Nothing ran. Draft first.","An earlier action may have run. Check the new frame.",
                "If unclear, ask before acting. Verify prior effects on the new frame.","No prior approval carries over. Prior approvals do not carry over.",
                "Inspect the effect with look on a settled screen before further input, even for a different edit. Do not repeat a submission."] {
        #expect(order(in:old) != nil,"\(old)")
    }
    for fact in ["The user stopped this attempt. It did not run. Their words: Not yet","Posted 63 of 72 characters. The field now reads: Dear","open_app failed: no such app"] {
        #expect(order(in:fact) == nil,"\(fact)")
    }
}

@MainActor @Test(arguments:["takeover","typed over","two typed","stop","speech","drop","planned"]) func interruptionNotesAreFacts(path: String) async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Write OAK")
    try await t.plain("a")
    switch path {
    case "takeover":
        let frames = t.line.frames
        try t.brain.pause(); t.brain.resume()
        try await t.brain.reassess(); try await t.drain()
        #expect(t.line.frames > frames)
        t.neutral("The user used the Mac","Write OAK")
    case "typed over":
        try await t.loop.submit("Write PINE")
        try await t.drain()
        t.neutral("Write PINE")
    case "two typed":
        try await t.loop.submit("Write PINE"); try await t.loop.submit("Write ELM")
        try await t.drain()
        t.neutral("Write PINE","Write ELM")
    case "stop":
        t.loop.stopTask(control:.button)
        try await t.loop.submit("Write PINE")
        try await t.drop()
        t.neutral("The user pressed Stop","Latest request from the user: Write PINE")
    case "speech":
        try await t.say("Write PINE under it")
        for _ in 0..<8 { t.clock.advance(.seconds(1)); try await t.drain() }
        t.neutral("Write PINE under it")
    default:
        if path == "drop" { try await t.drop() } else {
            t.loop.policy.connected(expiresAt:t.clock.now + .seconds(300))
            try await t.answer("OAK is there")
            t.loop.considerRenewal()
            try await t.until("next") { t.lines.count == 2 }
            t.line.emit(["type":"session.started"]); try await t.until("frame") { t.line.frames == 1 }
        }
        t.neutral("Latest request from the user: Write OAK","succeeded")
    }
    t.loop.stop()
}

// The card's end, with the user's words in full.
@MainActor @Test(arguments:["voice","stop","expired","takeover"]) func cardNotesAreFacts(source: String) async throws {
    let w = Withdrawal(), t = w.t
    try await w.start(source:source)
    try await w.propose()
    // The model's own stop has an answer of its own, so read the result of the act.
    let said: Set = source == "stop" ? ["Wait"] : []
    let result = t.line.sent.last { ($0["item"] as? Object)?["call_id"] as? String == "act1" }
    #expect(w.box.posts.isEmpty && String(describing:result ?? [:]).contains("did not run"))
    try await w.turn("later","Not yet, the second line is missing")
    t.neutral("It did not run",said:said)     // The service gave these words to the response itself.
    #expect(t.loop.requests.filter { $0 == "Not yet, the second line is missing" }.count == 1)
    try await t.drop()
    t.neutral("Latest request from the user: Not yet, the second line is missing",said:said)
    t.loop.stop()
}

// Words said while a call runs come with its result, as the user said them.
@MainActor @Test func wordsSaidOverRunningWorkAreFacts() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Write OAK")
    var open = false
    t.dispatch = { _,_ in
        while !open { await shortWait() }
        return BatchResult([.ok])
    }
    let line = t.line
    t.created("a")
    line.emit(["type":"response.output_item.done","response_id":"a","item":["type":"function_call","name":"act","call_id":"a",
               "arguments":#"{"frame_id":"f_\#(line.frames)","commands":[{"do":"click","x":20,"y":20}]}"#]])
    try await t.until("running") { line.executed.count == 1 }
    line.emit(["type":"session.input_transcript.delta","delta":"Put PINE under it"])
    for _ in 0..<400 { await Task.yield() }
    open = true
    try await t.until("result") { line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == "a" } }
    try await t.drain()
    t.neutral("What the user said since this call's response began","Put PINE under it")
    t.loop.stop()
}

// Whatever the model gets wrong, the board, the card tools and memory say what they did.
@MainActor @Test func toolRepliesAreFacts() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Write OAK")
    let calls: [Object] = [["op":"create","goal":"Write OAK"],[:],["op":"nothing"],["op":"create"],["op":"revise","id":"t1"],["op":"revise","id":"t9","goal":"x"],
        ["op":"wait","id":"t1"],["op":"wait","id":"t1","condition":"A reply arrives","kind":"timed"],["op":"wait","id":"t1","condition":"A reply arrives","kind":"daily"],
        ["op":"wait","id":"t1","condition":"A reply arrives","check_seconds":0],["op":"wait","id":"t1","condition":"A reply arrives","check_seconds":60,"deadline_seconds":0],
        ["op":"wait","id":"t1","condition":"A reply arrives","check_seconds":60,"deadline_seconds":300],["op":"progress","id":"t1"],
        ["op":"progress","id":"t1","note":"Half is there"],["op":"done","id":"t1"],["op":"list"],["op":"done","id":"t1","result":"OAK is there"],["op":"cancel","id":"t1"]]
    var failed = 0
    for call in calls { if try await t.tool(call)["status"] as? String == "failed" { failed += 1 } }
    #expect(failed >= 8)
    t.neutral("done needs a non-empty result","A reply arrives")
    try await t.loop.submit("Write PINE")
    _ = try await t.tool(["op":"create","goal":"Write PINE"])
    _ = try await t.tool(["op":"wait","id":"t2","condition":"A reply arrives","check_seconds":5,"deadline_seconds":20])
    try await t.answer("Watching")
    for _ in 0..<30 { t.clock.advance(.seconds(1)); try await t.drain() }
    t.neutral("Write PINE")
    let boundary = MemoryStore.boundary
    #expect(order(in:boundary) == nil && boundary.contains("past sessions"))
    t.loop.stop()
}

@MainActor @Test func aMalformedCallAndAnEmptyReplyAreFacts() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Write OAK")
    t.line.legacyActions = false
    try await t.plain("bad",arguments:#"{"frame_id":"f_\#(t.line.frames)","commands":[{"do":"click","x":20,"y":20}]}"#)
    t.neutral("No input ran")
    let sent = t.line.creates
    t.created("empty"); t.line.emit(["type":"response.completed","response":["id":"empty"]])
    try await t.drain()
    if t.line.creates > sent { t.neutral("The user has no answer yet") }
    t.loop.stop()
}

// Schemas say what a parameter does.
@MainActor @Test func everySchemaTextIsAFact() throws {
    var settings = ModelSettings()
    settings.observeChange = true
    settings.memory = true
    settings.extraTools = [TaskBoard.tool,Scratchpad.showTool,Scratchpad.controlTool]
    let backend = (Prompt.config(settings:settings)["delegation"] as? Object)?["responses"] as? Object
    let tools = try #require(backend?["tools"] as? [Object])
    #expect(tools.count >= 9)
    func descriptions(_ value: Any) -> [String] {
        if let list = value as? [Any] { return list.flatMap(descriptions) }
        guard let object = value as? Object else { return [] }
        return ((object["description"] as? String).map { [$0] } ?? []) + object.values.flatMap(descriptions)
    }
    let texts = descriptions(tools)
    #expect(texts.count > 35)
    for text in texts { #expect(order(in:text) == nil,"\(order(in:text) ?? "")") }
    let all = texts.joined(separator:"\n")
    for fact in [Prompt.declares,"5-second countdown","A double click is an act of its own","change in the result is"] { #expect(all.contains(fact),"\(fact)") }
}

// A wait that a cancelled task also keeps, so a loop around it never starves the main actor.
func shortWait() async { await Task { try? await Task.sleep(for:.milliseconds(1)) }.value }
