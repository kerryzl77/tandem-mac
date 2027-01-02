import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// What the log file on disk holds of typed text. When a call arrives nobody knows yet where its text
// goes, so that row has a count. The text comes with the result, unless a password field had the keyboard.
// The file is written by the product's EventLog, from every row and every event of the session.

private enum Field: String, CaseIterable { case ordinary, clicked, before, after, running, waiting, declined, unparsable }

@MainActor @Test(arguments:Field.allCases) private func theLogFileNeverHoldsAPassword(field: Field) async throws {
    let t = Talk()
    try await t.start()
    let first = t.line
    first.legacyActions = false
    var secure = false; let open = field != .running
    t.loop.secureInput = { secure }
    t.dispatch = { act,approved in
        t.loop.guardEffect(act,approved:approved)
        let words = act.commands.contains(.type("PINE"))
        while !open && !words && !Task.isCancelled { await shortWait() }
        // The click in this batch gave the keyboard to a password field, as the executor reports it.
        var result = field == .clicked && !words ? BatchResult([.ok,.failed],note:InputFailure.protectedField.description)
            : BatchResult(Array(repeating:.ok,count:act.commands.count))
        result.posted_characters = field == .clicked && !words ? 0 : 3
        if field == .after && !words { secure = true }
        t.loop.effectFinished(result)
        return result
    }
    func act(_ text: String, effect: String = "none") -> String {
        var fields: Object = ["frame_id":"f_\(t.line.frames)","effect":effect,"status":"Typing \(text)",
                              "commands":[["do":"click","x":20,"y":20],["do":"type","text":text]]]
        if effect == "external" { fields["send"] = ["kind":"message","authority":"ordinary","recipient":"Robin","body":text] }
        return String(decoding:try! JSONSerialization.data(withJSONObject:fields),as:UTF8.self)
    }
    try await t.loop.submit("Fill in the page")
    // An ordinary field in the same session, before the other one.
    try await t.plain("words",arguments:act("PINE"))
    secure = field == .before
    switch field {
    case .running:
        first.emit(["type":"response.output_item.done","item":["type":"function_call","name":"act","call_id":"x","arguments":act("OAK")]])
        try await t.until("running") { first.executed.count == 2 }
        secure = true
        first.emit(["type":"error","error":["message":LiveBrain.closedMessage]])
        try await t.until("connection lost") { t.log.count("connection_ended") == 1 }
        t.clock.advance(.seconds(1))
        try await t.until("next connection") { t.lines.count == 2 }
    case .waiting:
        // It is cut off before it runs.
        try t.brain.pause()
        first.emit(["type":"response.output_item.done","item":["type":"function_call","name":"act","call_id":"x","arguments":act("OAK")]])
        for _ in 0..<400 { await Task.yield() }
    case .declined: try await t.plain("x",arguments:act("OAK",effect:"external"))
    case .unparsable: try await t.plain("x",arguments:act("OAK") + "}")
    default: try await t.plain("x",arguments:act("OAK"))
    }
    secure = false
    if field != .running && field != .waiting { try await t.answer("Done.") }
    await t.finish()

    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:url) }
    let log = try EventLog(url:url,secret:"unused")
    for row in t.log.rows { log.write("local",row) }
    for line in t.lines {
        for row in line.rows { log.write("local",row) }
        for event in line.sent { log.write("send",event) }
    }
    let file = try String(contentsOf:url,encoding:.utf8)
    #expect(file.contains("OAK") == (field == .ordinary),"\(file.components(separatedBy:"\n").filter { $0.contains("OAK") })")
    #expect(file.contains("PINE"))
    // Nothing was refused or changed for the log: every act that was sent to the Mac kept its text.
    let reached = first.executed.flatMap(\.commands)
    #expect(reached.contains(.type("PINE")) && reached.contains(.type("OAK")) == ![.waiting,.declined,.unparsable].contains(field))
}
