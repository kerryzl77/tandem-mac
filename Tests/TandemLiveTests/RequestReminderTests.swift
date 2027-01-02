import AppKit
import Foundation
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemMemory
@testable import TandemSession

// Spec 4.2 and 9.2: a request goes on after a loss with one question to the model. If the next reply is text only and
// no action has run since, one reminder follows. The reply to it closes the request.
private let replaced = "The service connection was replaced while this request was in progress. The request is still open."

@MainActor private extension PolicyBench {
    var opened: Int { t.lines.flatMap(\.executed).filter { if case .openApp("Claude")? = $0.commands.first { true } else { false } }.count }
    var reminders: [String] { t.lines.flatMap(\.messages).filter { $0.contains(LiveBrain.reminderNote) } }
    var continued: [String] { t.lines.flatMap(\.messages).filter { $0.hasPrefix(replaced) } }
    var creates: Int { t.lines.map(\.creates).reduce(0,+) }
    var lastAct: String? { t.line.sent.compactMap { ($0["item"] as? Object)?["call_id"] as? String }.last { $0.hasPrefix("act") } }
    func openClaude() async throws { try await act([["do":"open_app","name":"Claude"]]) }
    // Live hears the words and opens a response that only looks.
    func hearAndLook(_ words: String) async throws {
        try await t.say(words); t.delegate("heard"); t.created("heard")
        t.line.emit(["type":"response.output_item.done","response_id":"heard","item":["type":"function_call","name":"look","call_id":"see","arguments":"{}"]])
        t.line.emit(["type":"response.completed","response":["id":"heard"]])
        try await t.until("the look") { replied("see") != nil }
        try await t.drain()
    }
    // A response nobody asked for takes the place of the one that was due and is not used.
    func discarded() async throws {
        t.delegate("extra"); t.created("extra")
        t.line.emit(["type":"response.output_text.done","response_id":"extra","text":"Unused."])
        t.line.emit(["type":"response.completed","response":["id":"extra"]])
        try await t.drain()
        let before = t.line.creates
        for _ in 0..<80 where t.line.creates == before { await pass(100) }
        #expect(t.line.creates == before + 1 && t.line.count("merged_retry") == 1)
    }
    func quiet(_ count: Int) async throws { await pass(25_000); try await t.drain(); #expect(creates == count,"\(creates) \(count)") }
}

// The morning of December 31: Muse is checked, Claude Code is asked for, a response is discarded, the reply is about
// Muse, and the connection is renewed.
@MainActor @Test(arguments:["on the same connection","renewed before the reply","dropped before the reply"])
func theMorningRequestOpensClaudeOnce(how: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reminder-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at:folder) }
    let b = PolicyBench(), t = b.t, store = try MemoryStore(directory:folder,enabled:true)
    t.loop.memory = store
    let words = "Okay, open cloud code desktop apps"
    try await b.start("Check that the note is in Muse"); try await b.look(); try await b.reply("The note is in Muse.")
    try await b.hearAndLook(words)
    try await b.discarded()
    let before = b.creates, frames = t.line.frames
    try await b.reply("The note is still in Muse.")
    #expect(b.creates == before + 1 && t.line.frames == frames + 1 && t.answers.last == "The note is still in Muse.")
    let told = try #require(b.reminders.first)
    #expect(b.reminders.count == 1 && told.contains(LiveBrain.reminderNote + words) && told.contains("Assistant: The note is still in Muse."),"\(told)")
    if how != "on the same connection" {
        try await b.renew(how.hasPrefix("renewed") ? .renewal : .drop)
        #expect(b.creates == before + 2 && b.continued.count == 1)       // One question on the new connection, without new speech.
    }
    let asked = b.creates
    try await b.openClaude()
    #expect(b.opened == 1 && b.world.place == PolicyWorld.claude && b.creates == asked + 1)
    try await b.reply("Claude is open.")
    try await b.quiet(asked + 1)
    #expect(b.opened == 1 && b.reminders.count == 1)
    let entries = store.tasks.filter { $0.title.contains("cloud code") }
    #expect(entries.count == 1 && entries.first?.finished == true && entries.first?.summary?.contains("Claude is open.") == true,"\(entries)")
    await b.end()
}

// Stop ends it, also after the reminder. A late call of the old response opens nothing.
@MainActor @Test(arguments:["after the reminder","before the reply","in the gap"]) func stopCancelsTheReminder(at: String) async throws {
    let b = PolicyBench(), t = b.t
    try await b.start("Check that the note is in Muse"); try await b.reply("It is there.")
    try await b.hearAndLook("Open Claude")
    switch at {
    case "in the gap":
        let count = t.lines.count
        t.line.close()
        try await t.until("gap") { t.log.count("connection_ended") == count }
        b.app.bubble.cancel("Stopped")
        await b.pass(5000)                      // The wait for the next connection ends here.
        #expect(!b.app.busy && t.lines.count == count)      // Stop in the gap ends the session.
    default:
        try await b.discarded()
        if at == "after the reminder" { try await b.reply("The note is there."); #expect(b.reminders.count == 1) }
        t.created("late"); try await t.drain()
        #expect(t.loop.stopTask(control:.button))
        t.line.emit(["type":"response.output_item.done","response_id":"late","item":["type":"function_call","name":"act","call_id":"late1",
            "arguments":#"{"frame_id":"f_\#(t.line.frames)","commands":[{"do":"open_app","name":"Claude"}],"effect":"none"}"#]])
        t.line.emit(["type":"response.completed","response":["id":"late"]])
        try await t.drain()
    }
    let creates = b.creates
    if b.app.busy { try await b.quiet(creates) }
    #expect(b.creates == creates && b.opened == 0 && b.reminders.count == (at == "after the reminder" ? 1 : 0) && b.continued.isEmpty)
    await b.end()
}

// The model decides. Claude is in front already, or the request is a question: the reply to the reminder closes it.
@MainActor @Test(arguments:["Open Claude","What time is it?"],[true,false]) func aReplyInTextClosesTheRequest(words: String,disrupted: Bool) async throws {
    let b = PolicyBench()
    if words == "Open Claude" { b.world.place = PolicyWorld.claude }
    try await b.start(words)
    if disrupted { try await b.renew(.drop); #expect(b.continued == [replaced]) }
    let before = b.creates
    try await b.reply("It is ready.")
    #expect(b.creates == before + (disrupted ? 1 : 0))      // Without a disruption the first reply closes it.
    if disrupted { try await b.reply("It is ready, as before.") }
    try await b.quiet(before + (disrupted ? 1 : 0))
    #expect(b.opened == 0 && b.reminders.count == (disrupted ? 1 : 0))
    await b.end()
}

// Only what ran after the disruption stands in for the reminder. What ran before is told in it.
@MainActor @Test(arguments:["ran before","ran after"]) func theReminderCountsFromTheDisruption(when: String) async throws {
    let b = PolicyBench()
    try await b.start("Open Claude and write the list")
    if when == "ran before" { try await b.openClaude() }
    try await b.renew(.drop)
    if when == "ran after" { try await b.openClaude() }
    let before = b.creates
    try await b.reply("I will write it now.")
    #expect(b.reminders.count == (when == "ran before" ? 1 : 0) && b.creates == before + b.reminders.count)
    if when == "ran before" {
        #expect(b.reminders[0].contains("Open Claude and write the list") && b.reminders[0].contains("succeeded"),"\(b.reminders)")
        try await b.act([PolicyBench.click(.canvas)])
        try await b.reply("Written.")
        try await b.quiet(before + 2)
    } else { try await b.quiet(before) }
    #expect(b.opened == 1)
    await b.end()
}

// 4.2.3. An act of which nothing ran leaves the reminder due. One that ran, in part or perhaps, does not, and neither does
// a card the user stopped. Without a disruption there is none at all.
private let nothingRan = ["a point outside the picture","an unknown key","a malformed send","an unknown effect","no commands","a layout that changed for a moment","sleep before the press"]
private let somethingRan = ["an app not found","an app opened","a click","typing cut off","a card the user stopped","an approved press with an unknown result"]
@MainActor private func run(_ what: String,on b: PolicyBench) async throws {
    let w = b.world, other = DisplayGeometry(id:2,x:100,y:0,widthPt:100,heightPt:100,scale:1), posts = b.t.reviewExecutor.postedCount
    var expected = ["failed invalid_command"], events = false
    w.body = "Hello"
    switch what {
    case "a point outside the picture": try await b.act([["do":"click","x":500,"y":500]])
    case "an unknown key": try await b.act([["do":"key","chord":"nosuchkey"]])
    case "a malformed send": try await b.act([PolicyBench.click(.send)],effect:"external",send:["kind":5])
    case "an unknown effect": try await b.act([PolicyBench.click(.canvas)],effect:"nosucheffect")
    case "no commands":
        let line = b.t.line, call = "act-bare\(line.sent.count)"
        b.t.created(call)
        line.emit(["type":"response.output_item.done","response_id":call,"item":["type":"function_call","name":"act","call_id":call,
            "arguments":#"{"frame_id":"f_\#(line.frames)","effect":"none"}"#]])
        line.emit(["type":"response.completed","response":["id":call]])
        try await b.t.until("the result") { b.replied(call) != nil }
        try await b.t.drain()
    case "a layout that changed for a moment":
        b.record(b.t.line.frames); w.second = other
        try await b.act([PolicyBench.click(.canvas)],frame:b.t.line.frames)
        w.second = nil; expected = ["skipped stale_context"]
    case "sleep before the press":
        let dispatch = try #require(b.t.dispatch)
        b.t.dispatch = { act,approved in
            if approved { b.willSleep(); b.t.clock.suspend(.seconds(5)); b.didWake() }
            return await dispatch(act,approved)
        }
        #expect(try await b.send(key:true)); expected = ["skipped"]
    case "an app not found": try await b.act([["do":"open_app","name":"Broken"]]); expected = ["failed execution_failed"]
    case "an app opened": try await b.openClaude(); expected = ["succeeded"]
    case "a click": try await b.act([PolicyBench.click(.canvas)]); expected = ["succeeded"]; events = true
    case "typing cut off":
        w.body = ""; w.onText = { if w.body.count == 3 { w.onText = nil; w.second = other } }
        try await b.act([["do":"type","text":"abcdef"]])
        w.second = nil; expected = ["failed execution_failed"]; events = true
        #expect(w.body == "abc")
    case "a card the user stopped": #expect(try await b.send(key:true) { b.app.bubble.answer(false) }); expected = ["skipped"]
    default: b.unknownResult = true; #expect(try await b.send(key:true)); expected = ["failed execution_failed"]; events = true
    }
    #expect(b.results() == expected && (b.t.reviewExecutor.postedCount > posts) == events,"\(what): \(b.results())")
}
@MainActor @Test(arguments:nothingRan + somethingRan,[true,false]) func onlyWorkThatMayHaveRunStandsInForTheReminder(what: String,disrupted: Bool) async throws {
    let b = PolicyBench()
    try await b.start("Tell Robin hello")
    if disrupted { try await b.renew(.drop) }
    try await b.look()
    let work = b.t.loop.conversation.workDone
    try await run(what,on:b)
    #expect((b.t.loop.conversation.workDone > work) == (somethingRan.contains(what) && what != "a card the user stopped"))
    let before = b.creates, count = disrupted && nothingRan.contains(what) ? 1 : 0
    try await b.reply("I will.")
    #expect(b.reminders.count == count && b.creates == before + count,"\(b.reminders)")
    if count == 1 {
        // The attempt is told as it was. The same thing again brings no second reminder.
        let told = try #require(b.reminders.first), status = try #require(b.results().first?.components(separatedBy:" ").first)
        #expect(told.contains("Tell Robin hello") && told.contains(status),"\(told)")
        try await run(what,on:b)
        let again = b.creates
        try await b.reply("I will.")
        #expect(b.creates == again)
    }
    try await b.quiet(b.creates)
    #expect(b.reminders.count == count)
    await b.end()
}

// A card's command could not be read, so nothing ran. The record, the task and the user's note say so, nothing is called
// unknown, and the next send gets an ordinary card.
@MainActor @Test(arguments:["an unknown key","a point outside the picture"],["external","payment"])
func aCardWhoseCommandWasInvalidIsToldAsNotRun(what: String,effect: String) async throws {
    let b = PolicyBench(), t = b.t, posts = t.reviewExecutor.postedCount
    let timed = effect == "external" ? 1 : 0        // The bench counts only cards with a countdown.
    try await b.start("Tell Robin hello"); try await b.look(); b.world.body = "Hello"
    try await t.create("Tell Robin hello")
    let command: Object = what == "an unknown key" ? ["do":"key","chord":"nosuchkey"] : ["do":"click","x":500,"y":500]
    let send: Object? = effect == "external" ? ["kind":"message","authority":"ordinary","recipient":"Robin","body":"Hello"] : nil
    let opened = try await b.act([command],effect:effect,send:send) { if effect == "payment" { b.app.bubble.answer(true) } }
    #expect(opened && b.cards == timed && b.results() == ["failed invalid_command"] && t.reviewExecutor.postedCount == posts,"\(b.why())")
    #expect(b.replied(b.lastAct)?["next_step"] as? String == "This attempt posted no input. Its card is closed.")
    func records() -> [String] { t.loop.conversation.lines(unsent:[],secure:false).map(\.text).filter { $0.hasPrefix(Conversation.record) } }
    #expect(records().count == 1 && records().first?.contains("The action did not run. 0 inputs were posted.") == true && records().first?.contains("unknown") == false,"\(records())")
    let task = try await t.tasks(["op":"progress","id":"t1","note":"The key was wrong"])["tandem_record"] as? Object
    #expect(task?["card"] as? String == "approved" && task?["outcome"] as? String == "did not run","\(task ?? [:])")
    #expect(try await b.send(key:true))
    let card = b.panel.cards.last
    #expect(b.cards == timed + 1 && b.posts == 1 && card?.seconds == 5,"\(b.why())")
    #expect(card?.text.contains("twice") == false && card?.text.contains("already posted") == false,"\(card?.text ?? "")")
    #expect(records().count == 2 && records().last?.contains("The action ran") == true,"\(records())")
    try await b.reply("Sent.")
    #expect(t.answers.last?.hasPrefix("Sent.") == true && t.answers.last?.contains("unknown") == false,"\(t.answers)")
    await b.end()
}

// Only a batch of which nothing ran counts as not run. What ran before an invalid rest stays as it was.
@Test func anInvalidRestLeavesWhatRanAsItWas() {
    func result(_ rows: [CommandResult],press: Int? = nil,before: Int = 0,typed: Int? = nil) -> BatchResult {
        var out = BatchResult(rows); out.press = press; out.ranBefore = before; out.posted_characters = typed; return out
    }
    let nothing = result([.invalid,.invalid]), ran = result([.ok,.invalid],press:0), behind = result([.ok,.invalid],before:1)
    #expect(nothing.skippedWithoutInput && nothing.reach() == .nothing && !nothing.pressRan)
    #expect(!ran.skippedWithoutInput && ran.reach() == .part(1) && ran.pressRan)
    #expect(behind.skippedWithoutInput && behind.reach() == .nothing)
    #expect(!result([.invalid],typed:3).skippedWithoutInput && result([.invalid],typed:3).reach() == .unknown)
    #expect(!result([.failed]).skippedWithoutInput && result([.failed]).reach() == .unknown)
}

// The result of a press is lost with its connection. The press counts, the loss is a disruption of its own, and the one
// reminder after it says what ran.
@MainActor @Test func aLostResultCountsAsWorkAndIsTold() async throws {
    let b = PolicyBench()
    try await b.start("Tell Robin hello"); try await b.renew(.drop); try await b.look(); b.world.body = "Hello"
    let work = b.t.loop.conversation.workDone, count = b.t.lines.count
    b.loseResult = true
    #expect(try await b.send(key:true)); try await b.reconnected(count)
    #expect(b.t.loop.conversation.workDone == work + 1 && b.posts == 1)
    try await b.reply("Sent.")
    #expect(b.reminders.count == 1 && b.reminders.first?.contains("The action ran") == true,"\(b.reminders)")
    try await b.reply("It was sent.")
    try await b.quiet(b.creates)
    #expect(b.reminders.count == 1 && b.posts == 1 && b.cards == 1)
    await b.end()
}

// A touch alone is no disruption. One that left a response unused, and brought the request to the model again, is.
@MainActor @Test(arguments:["a response was open","after the answer","during a look"]) func aTouchCountsOnlyWithAResponseUnused(when: String) async throws {
    let b = PolicyBench(), t = b.t
    try await b.start("Open Claude"); try await b.look()
    if when == "a response was open" { t.created("cut"); try await t.drain() }
    if when == "after the answer" { try await b.reply("It is open.") }
    if when == "during a look" {
        t.created("cut")
        var holding = true, waiting = false
        t.settle = { while holding { waiting = true; try Task.checkCancellation(); await Task.yield() }; return true }
        t.line.emit(["type":"response.output_item.done","response_id":"cut","item":["type":"function_call","name":"look","call_id":"cutlook","arguments":"{}"]])
        t.line.emit(["type":"response.completed","response":["id":"cut"]])
        try await t.until("the look") { waiting }
        for _ in 0..<200 { await Task.yield() }
        b.input(.mouseDown); b.input(.mouseUp); holding = false; try await t.drain()
    } else { b.input(.mouseDown); b.input(.mouseUp) }
    for _ in 0..<40 where t.loop.paused { await b.pass(250) }
    await b.pass(1000)
    if when == "a response was open" { t.line.emit(["type":"response.completed","response":["id":"cut"]]); try await t.drain() }
    let asked = b.creates
    if t.line.owed > 0 { try await b.reply("It is open.") }
    #expect(b.reminders.count == (when == "a response was open" ? 1 : 0) && b.creates == asked + b.reminders.count)
    if !b.reminders.isEmpty { try await b.reply("It is open, as before.") }
    try await b.quiet(asked + b.reminders.count)
    await b.end()
}

// Another loss after the reminder asks once more and gives no second reminder.
@MainActor @Test func aSecondLossGivesNoSecondReminder() async throws {
    let b = PolicyBench()
    try await b.start("Open Claude"); try await b.renew(.drop); try await b.reply("I will.")
    #expect(b.reminders.count == 1)
    try await b.renew(.drop)
    #expect(b.continued.count == 2)
    let before = b.creates
    try await b.reply("I will.")
    try await b.quiet(before)
    #expect(b.reminders.count == 1)
    await b.end()
}

// Words said on the new connection were never interrupted. They get their request and no reminder. The same words said
// just before the loss do.
@MainActor @Test(arguments:["after the loss","before the loss"]) func onlyInterruptedWordsAreRemindedOf(said: String) async throws {
    let b = PolicyBench()
    try await b.start("Read the thread"); try await b.reply("It is open.")
    if said == "before the loss" { try await b.t.say("Open Claude") }
    try await b.renew(.drop)
    if said == "after the loss" { try await b.t.say("Open Claude") }
    await b.pass(9000)
    #expect(b.t.line.creates == 1 && b.reminders.isEmpty)
    try await b.reply("I will.")
    await b.pass(2000)
    let count = said == "before the loss" ? 1 : 0
    #expect(b.reminders.count == count && b.t.line.creates == 1 + count)
    if count == 1 { try await b.reply("I will.") }
    try await b.quiet(b.creates)
    #expect(b.reminders.count == count)
    await b.end()
}

// Newer words that arrive while the reminder's picture is taken take its place.
@MainActor @Test func aNewerCorrectionTakesTheRemindersPlace() async throws {
    let b = PolicyBench(), t = b.t
    try await b.start("Open Claude"); try await b.renew(.drop)
    var holding = true, waiting = false
    t.settle = { while holding { waiting = true; try Task.checkCancellation(); await Task.yield() }; return true }
    let before = b.creates
    t.created("text"); t.line.emit(["type":"response.output_text.done","response_id":"text","text":"I will."])
    t.line.emit(["type":"response.completed","response":["id":"text"]])
    try await t.until("the picture") { waiting }
    t.line.emit(["type":"session.input_transcript.delta","delta":"Open Muse instead"])
    for _ in 0..<200 { await Task.yield() }
    holding = false
    try await t.drain(); await b.pass(8000)
    #expect(b.reminders.isEmpty && b.creates == before + 1 && t.line.messages.last?.contains("Open Muse instead") == true,"\(t.line.messages)")
    await b.end()
}

// 9.2. The connection drops at second three of the countdown. The old card never sends.
@MainActor @Test(arguments:["goes on","Stop in the gap"]) func aDropDuringTheCountdown(then: String) async throws {
    let b = PolicyBench(), t = b.t, request = "Tell Robin hello"
    try await b.start(request); try await b.look(); b.world.body = "Hello"
    let count = t.lines.count
    #expect(try await b.send(key:false) { await b.pass(3000); t.line.close(); try await t.until("gap") { t.log.count("connection_ended") == count } })
    #expect(b.posts == 0 && b.world.body == "Hello" && !b.app.decision.pending)
    if then != "goes on" { b.app.bubble.cancel("Stopped") }
    if then == "goes on" { try await b.reconnected(count) }
    await b.pass(7000)
    #expect(b.posts == 0 && b.cards == 1)
    guard then == "goes on" else {
        #expect(b.continued.isEmpty && t.lines.count == count && !b.app.busy)
        return await b.end()
    }
    #expect(t.line.creates == 1 && b.continued.count == 1 && b.continued[0].hasPrefix(replaced),"\(b.continued)")
    let seed = t.seeds.last?.joined(separator:"\n") ?? ""
    #expect(seed.contains("Latest request from the user: " + request) && seed.contains("did not run") && t.line.frames >= 1,"\(seed)")
    #expect(!seed.contains("That was answered") && !b.continued[0].contains("answered"))
    #expect(try await b.send(key:false))
    #expect(b.posts == 1 && b.cards == 2 && b.panel.cards.last?.seconds == 5,"\(b.why())")
    try await b.reply("Sent.")
    try await b.quiet(b.creates)
    #expect(b.posts == 1 && b.reminders.isEmpty)
    await b.end()
}

// The press landed and the connection dropped. The facts say so, also in the reminder. Tandem presses nothing itself.
@MainActor @Test func aDropAfterTheSendSendsNothingAgain() async throws {
    let b = PolicyBench()
    try await b.start(); try await b.look(); b.world.body = "Hello"
    b.loseResult = true
    let count = b.t.lines.count
    #expect(try await b.send(key:false)); try await b.reconnected(count)
    #expect(b.posts == 1 && b.continued.count == 1 && b.continued[0].contains("The action ran"),"\(b.continued)")
    try await b.reply("Sent.")
    #expect(b.reminders.count == 1 && b.reminders[0].contains("The action ran"),"\(b.reminders)")
    let asks = b.reminders[0].replacingOccurrences(of:"Tell Robin hello",with:"").lowercased()
    #expect(!["send it","again?","try","please","should","must","confirm"].contains { asks.contains($0) },"\(asks)")
    try await b.reply("It was sent.")
    try await b.quiet(b.creates)
    #expect(b.posts == 1 && b.cards == 1 && b.reminders.count == 1)
    await b.end()
}

// The recheck after a touch carries the words. The result of the send that follows does not call them new.
@MainActor @Test(arguments:["delegated","only heard","said while paused"],["touch","touch, then a drop"])
func wordsBeforeASendAreNotNewInItsResult(state: String,cut: String) async throws {
    let b = PolicyBench(), t = b.t
    try await b.start("Read the thread"); try await b.look(); try await b.reply("It is open."); b.world.body = "Hello"
    if state != "said while paused" { try await t.say("Send it."); if state == "delegated" { t.delegate("s"); try await t.drain() } }
    b.input(.mouseDown); b.input(.mouseUp)
    #expect(t.loop.paused)
    if state == "said while paused" { try await t.say("Send it.") }
    if cut.hasSuffix("drop") {
        let count = t.lines.count
        t.line.close(); try await b.reconnected(count)
    }
    for _ in 0..<40 where t.loop.paused { await b.pass(250) }
    await b.pass(6000)
    #expect(!t.loop.paused && t.line.creates > 0)
    #expect((t.line.messages + (t.seeds.last ?? []) + b.texts()).contains { $0.contains("Send it.") })
    #expect(try await b.send(key:false)); #expect(b.posts == 1,"\(b.why())")
    let result = b.replied(t.line.sent.compactMap { ($0["item"] as? Object)?["call_id"] as? String }.last { $0.hasPrefix("act") })
    #expect(result != nil && result?["heard_since_timer"] == nil && result?["heard_note"] == nil,"\(result ?? [:])")
    await b.end()
}

// A remark on the way is no answer, and neither is the answer to the words before it.
@MainActor @Test(arguments:["a voice remark","the same words again"]) func anOpenRequestIsNotToldAsAnswered(how: String) async throws {
    let b = PolicyBench(), t = b.t
    try await b.start("Read the thread"); try await b.reply("It is open.")
    if how == "a voice remark" {
        try await b.hearAndLook("Open the calendar.")
        try await t.voice("Let me look.")
    } else {
        b.world.body = "Hello"
        try await t.say("Send it."); t.delegate("one"); t.created("one"); try await t.drain()
        #expect(try await b.send(key:false,response:"one"))
        t.line.emit(["type":"response.completed","response":["id":"one"]])
        t.created("two"); try await t.drain()
        try await t.say(" Send it.")
        t.line.emit(["type":"response.output_text.done","response_id":"two","text":"Sent."])
        t.line.emit(["type":"response.completed","response":["id":"two"]])
        try await t.drain()
    }
    try await b.renew(.drop); await b.pass(9000)
    let told = (t.seeds.last ?? []).filter { $0.hasPrefix("About the latest") } + t.line.messages.filter { $0.contains(replaced) || $0.contains("aloud") }
    #expect(t.line.creates == 1 && !told.isEmpty)
    #expect(!told.contains { $0.contains("That was answered") || $0.contains("has answered since") },"\(told)")
    await b.end()
}

// 4.1. The earlier reply finishes partway through the correction. The model gets the request and the correction in order.
@MainActor @Test(arguments:["while it thinks","while it replies"]) func theCorrectionArrivesWholeWhileAnEarlierReplyFinishes(when: String) async throws {
    let b = PolicyBench(), t = b.t
    try await b.start("Read the thread"); try await b.reply("It is open.")
    try await t.say("Draft a note to Alice about Friday’s build."); t.delegate("one"); t.created("one"); try await t.drain()
    if when == "while it replies" { t.line.emit(["type":"response.output_text.delta","response_id":"one","delta":"I am"]); try await t.drain() }
    try await t.say(" Actually, make that")
    t.line.emit(["type":"response.output_text.done","response_id":"one","text":"I am on it."])
    t.line.emit(["type":"response.completed","response":["id":"one"]])
    try await t.drain()
    let before = t.line.sent.count
    try await t.say(" Bob and keep it as a draft.")
    await b.pass(6000)
    let given = b.texts(from:before).joined(separator:"\n")
    let places = ["Draft a note to Alice about Friday’s build.","Actually, make that","Bob and keep it as a draft."].map { given.range(of:$0)?.lowerBound }
    #expect(!places.contains(nil) && places.compactMap { $0 } == places.compactMap { $0 }.sorted() && t.line.creates == 2,"\(t.line.creates) \(given)")
    #expect(b.texts(from:before).filter { $0.contains("Bob and keep it as a draft.") }.count == 1,"\(given)")
    #expect(b.posts == 0)
    await b.end()
}
