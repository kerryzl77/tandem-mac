import Foundation
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// A transcript can split a character: a letter and its accent, or an emoji and its skin tone, arrive in two pieces.
// Whatever comes between them, the model gets the whole request, and a text that quotes its start or its end quotes it right.
@MainActor private func quotes(_ text: String,_ lead: String) -> [String] {
    text.components(separatedBy:lead + "“").dropFirst().compactMap { $0.components(separatedBy:"”").first }
}
@MainActor private func texts(_ b: PolicyBench) -> [String] { (0..<b.t.lines.count).flatMap { b.texts(line:$0) } + b.t.seeds.flatMap { $0 } }

@MainActor @Test(arguments:[["Write cafe","\u{301} on the list"],["Send 👍","🏽 to Robin"],["Write cafe"," on the list"]],["touch","drop","handover","response ran"])
func aSplitCharacterStaysWhole(parts: [String],cut: String) async throws {
    let b = PolicyBench(), t = b.t, whole = parts.joined()
    try await b.start("Read the thread"); try await b.look(); try await b.reply("It is open.")
    b.world.body = "Hello"
    try await t.say(parts[0])
    switch cut {
    case "touch":
        t.delegate("one"); try await t.drain()
        b.input(.mouseDown); b.input(.mouseUp)
        try await t.say(parts[1])
        for _ in 0..<40 where t.loop.paused { await b.pass(250) }
    case "drop":
        try await b.renew(.drop)
        try await t.say(parts[1])
    case "handover":
        try await t.say(parts[1])
    default:
        t.delegate("one"); t.created("one"); try await t.drain()
        t.line.emit(["type":"response.output_text.delta","response_id":"one","delta":"I am"]); try await t.drain()
        try await t.say(parts[1])
        t.line.emit(["type":"response.output_text.done","response_id":"one","text":"I am on it."])
        t.line.emit(["type":"response.completed","response":["id":"one"]]); try await t.drain()
    }
    await b.pass(9000)
    let all = texts(b), scalars = Array(whole.unicodeScalars)
    // One text gives the request, whole.
    #expect(all.contains { $0.contains(whole) },"\(all.suffix(6))")
    for text in all {
        for start in quotes(text,"had only its start: ") + quotes(text,"First the user said: ") + quotes(text,"You had its start before: ") {
            #expect(scalars.starts(with:start.unicodeScalars),"start: \(start)")
        }
        for rest in quotes(text,"After that the user said: ") {
            #expect(scalars.reversed().starts(with:rest.unicodeScalars.reversed()),"rest: \(rest)")
        }
    }
    // The next result calls nothing new that the model was given before.
    let asked = t.line.creates
    #expect(asked > 0)
    #expect(try await b.send(key:false)); #expect(b.posts == 1,"\(b.why())")
    let result = b.replied(t.line.sent.compactMap { ($0["item"] as? Object)?["call_id"] as? String }.last { $0.hasPrefix("act") })
    #expect(result != nil && result?["heard_since_timer"] == nil,"\(result ?? [:])")
    await b.end()
}

// Over 200,000 characters the working copy is shortened. The opening, the mark and the final correction arrive, once.
@MainActor @Test(arguments:["touch","drop","handover"]) func aShortenedRequestKeepsItsCorrection(cut: String) async throws {
    let b = PolicyBench(), t = b.t, opening = "Open the list of names.", correction = " No, open the calendar."
    try await b.start("Read the thread"); try await b.look(); try await b.reply("It is open.")
    b.world.body = "Hello"
    try await t.say(opening)
    for n in 0..<21 { try await t.say(String(repeating:" word\(n)",count:10_000 / " word\(n)".count)) }
    if cut == "touch" { b.input(.mouseDown); b.input(.mouseUp) }
    if cut == "drop" { try await b.renew(.drop) }
    try await t.say(correction)
    for _ in 0..<40 where t.loop.paused { await b.pass(250) }
    await b.pass(9000)
    let given = cut == "drop" ? texts(b) : b.texts()
    #expect(t.line.creates > 0 && given.contains { $0.contains(opening) } && given.contains { $0.contains(correction.dropFirst()) })
    #expect(try await b.send(key:false)); #expect(b.posts == 1,"\(b.why())")
    let result = b.replied(t.line.sent.compactMap { ($0["item"] as? Object)?["call_id"] as? String }.last { $0.hasPrefix("act") })
    #expect(result != nil && result?["heard_since_timer"] == nil,"\((result?["heard_since_timer"] as? String ?? "").suffix(200))")
    await b.end()
}
