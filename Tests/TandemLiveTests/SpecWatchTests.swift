import ClockSupport
import Foundation
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemLive
@testable import TandemSession

// The owner's spec, sections 6.1, 6.2 and 9.1, through the product's own controller, card, countdown, loop and board.

// A build is watched until three, and a second thing without a limit. The send card opens two seconds before three.
@MainActor @Test func aSendCardOpenedBeforeTheDeadlineSendsOnceAndTheOtherWatchGoesOn() async throws {
    let b = PolicyBench(), t = b.t
    var notices = [String]()
    let shown = t.loop.onNotice
    t.loop.onNotice = { notices.append($0); shown?($0) }
    func state() -> [TaskBoard.State] { t.loop.board.items.map(\.state) }
    func checks() -> [[String]] { t.log.rows.filter { $0["type"] as? String == "watch_wake" }.compactMap { $0["tasks"] as? [String] } }
    try await b.start("Watch the build until three and tell Robin. Watch the export too."); try await b.look()
    try await t.tasks(["op":"create","goal":"Tell Robin how the build ends"])
    try await t.tasks(["op":"create","goal":"Say when the export ends"])
    try await t.tasks(["op":"wait","id":"t1","condition":"The build ended","deadline_seconds":60])
    try await t.tasks(["op":"wait","id":"t2","condition":"The export ended"])
    try await b.reply("Watching.")
    let limit = try #require(t.loop.board.items[0].watch?.deadline)
    t.clock.advance(limit - .seconds(4) - t.clock.now)
    await t.loop.pump(changed:true,now:t.clock.now)
    try await t.drain()
    try #require(checks() == [["t1","t2"]])
    try await t.tasks(["op":"progress","id":"t1","note":"The build passed"])
    try await b.look()
    b.world.body = "The build passed"
    t.clock.advance(limit - .seconds(2) - t.clock.now)
    var late = false
    let opened = try await b.send(key:false) { await b.pass(2_500); late = b.posts == 0 && b.app.decision.pending && t.clock.now > limit }
    #expect(opened && late)
    #expect(b.posts == 1 && b.cards == 1,"\(b.why())")
    try await b.reply("Sent. The export still runs.")
    let before = checks().count
    for _ in 0..<40 {
        t.clock.advance(.seconds(30)); await t.loop.pump(changed:true,now:t.clock.now); try await t.drain()
        if !t.brain.idle { try await b.reply("The export still runs.") }
    }
    let later = checks().dropFirst(before)
    #expect(!later.isEmpty && later.allSatisfy { $0 == ["t2"] },"\(later)")
    #expect(b.posts == 1 && t.log.count("watch_expired") == 1 && notices.filter { $0.hasPrefix("Stopped watching: ") }.count == 1,"\(notices)")
    #expect(state() == [.needsUser,.waiting] && t.loop.board.items[0].progress == "The build passed")
    await b.end()
}

// A build is watched and its result goes to Robin. The user asks for a note meanwhile, and the build ends while the note
// is written. The note comes first and whole, then one check, then one send with the usual card. A build that still runs
// is checked and nothing is sent.
@MainActor @Test(arguments:[true,false]) func aNoteBesideAWatchComesFirstAndTheCheckFollows(ended: Bool) async throws {
    let b = PolicyBench(), t = b.t
    var checks: Int { t.log.count("watch_wake") }
    try await b.start("Watch the build and tell Robin how it ends."); try await b.look()
    try await t.tasks(["op":"create","goal":"Tell Robin how the build ends"])
    try await t.tasks(["op":"wait","id":"t1","condition":"The build ended","deadline_seconds":3600])
    try await b.reply("Watching.")
    let watch = try #require(t.loop.board.items.first?.watch)
    b.world.place = PolicyWorld.claude
    try await b.next(" Write a note that says buy milk")
    // The screen changes while the note is typed. That may be the build or the note itself.
    b.world.onText = { b.world.onText = nil; Task { @MainActor in await t.loop.pump(changed:true,now:t.clock.now) } }
    try await b.act([["do":"type","text":"buy "]])
    await t.loop.pump(changed:true,now:t.clock.now); try await t.drain()
    #expect(checks == 0)
    try await b.act([["do":"type","text":"milk"]])
    #expect(b.world.drafts["Claude"] == "buy milk" && checks == 0)
    try await b.reply("The note is written.")
    #expect(t.loop.board.items.first?.watch?.deadline == watch.deadline && t.loop.board.items.first?.watch?.condition == watch.condition)
    t.clock.advance(.seconds(30)); await t.loop.pump(changed:false,now:t.clock.now); try await t.drain()
    #expect(checks == 1 && b.posts == 0,"idle \(t.brain.idle), creates \(t.line.creates), \(b.tail(30))")
    b.world.place = PolicyWorld.muse
    try await b.look()
    if ended {
        b.world.body = "The build passed"
        #expect(try await b.send(key:false))
        try await t.tasks(["op":"done","id":"t1","result":"Told Robin"])
        try await b.reply("Told Robin.")
    } else { try await b.reply("The build still runs.") }
    t.clock.advance(.seconds(60)); await t.loop.pump(changed:false,now:t.clock.now); try await t.drain()
    #expect(checks == 1 && b.posts == (ended ? 1 : 0) && b.cards == (ended ? 1 : 0),"\(b.why())")
    #expect(t.loop.board.items.map(\.state) == [ended ? .done : .waiting] && b.world.drafts["Claude"] == "buy milk")
    await b.end()
}

// A spoken request with a pause in it and a correction at the end. Up to 200,000 characters the model gets every one of
// them. Above that it gets the opening, the marker and the newest words. No event is larger than the 256 KiB that the
// channel takes, with the largest screenshot in it.
@MainActor @Test(arguments:[17_000,200_000,200_001,230_000],["recheck","handover"]) func aLongSpokenRequestReachesTheModelAfterAPause(size: Int,route: String) async throws {
    let line = LongLine(), t = "把发票放进文件夹。", clock = ManualClock(), opening = "Rename the invoices in this folder. ", tail = "Correction: rename only the last invoice."
    let brain = LiveBrain(transport:line,log:line,capture:{ (Frame(id:"f",bounds:CGRect(x:0,y:0,width:100,height:100),width:100,height:100),Data(count:180*1024),1) },
                          execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    brain.clock = clock
    var heard = [String]()
    brain.onSpokenRequest = { _,words in heard.append(words) }
    brain.onResumeSpeech = { brain.resume(); return true }
    let run = Task { try await brain.run {} }
    defer { line.stream.finish(); run.cancel() }
    line.emit(["type":"session.started"])
    let room = size - opening.count - tail.count
    let body = String(String(repeating:t,count:room / t.count + 1).prefix(room - 1)) + "."
    let whole = opening + body + tail
    try #require(whole.count == size)
    var rest = Substring(opening + body)
    while !rest.isEmpty { line.emit(["type":"session.input_transcript.delta","delta":String(rest.prefix(10_000))]); rest = rest.dropFirst(10_000) }
    func settle(_ done: () -> Bool) async { for _ in 0..<200_000 where !done() { await Task.yield() } }
    await settle { brain.currentRequest.hasSuffix(body.suffix(200)) }
    _ = try brain.pause()
    line.emit(["type":"session.input_transcript.delta","delta":tail])
    await settle { heard.last?.hasSuffix(tail) == true }
    // Either the recheck after the pause takes the words along, or they are handed over first.
    if route == "recheck" { brain.resume(); try await brain.reassess() }
    else { for _ in 0..<40 where !line.joined.contains(tail) { clock.advance(.milliseconds(250)); for _ in 0..<200 { await Task.yield() } } }
    for _ in 0..<500 { await Task.yield() }
    // The words before the pause go out once. The request names them and goes on with what came after.
    let told = line.joined, first = opening + body, once = told.components(separatedBy:opening).count == 2
    let all = told.contains(whole) || told.contains(first) && told.contains("[previous_request]" + tail)
    #expect(line.largest <= 256*1024,"\(line.largest) bytes in one event")
    if size <= 200_000 {
        #expect(all && once,"\(line.texts.map { "\($0.count): " + $0.prefix(70) + " ... " + $0.suffix(70) })")
        #expect(!line.rows.contains { $0["type"] as? String == "request_copy_shortened" })
    } else {
        let cut = !told.contains(whole) && told.contains(opening) && told.contains("left out of this copy") && told.contains(tail)
        #expect(cut,"\(told.count) characters went out")
        #expect(line.rows.contains { $0["type"] as? String == "request_copy_shortened" })
    }
}

@MainActor private final class LongLine: Brain, SessionLog {
    let (events, stream) = AsyncStream<Data>.makeStream()
    var sent = [Object](), rows = [Object](), largest = 0
    func connect(key: String) async throws {}
    func send(_ event: Object) throws {
        largest = max(largest,try JSONSerialization.data(withJSONObject:event,options:[.withoutEscapingSlashes]).count)
        sent.append(event)
    }
    func close() { stream.finish() }
    func write(_ direction: String, _ event: Object) { rows.append(event) }
    func safe(_ text: String) -> String { text }
    func emit(_ event: Object) { stream.yield(try! JSONSerialization.data(withJSONObject:event)) }
    // Every text the model was given. A note is read as the model reads it, by its values.
    var texts: [String] {
        sent.compactMap { ($0["item"] as? Object)?["content"] as? [Object] }.flatMap { $0 }.compactMap { $0["text"] as? String }.flatMap { text -> [String] in
            guard let note = try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object else { return [text] }
            return (note["takeover"] as? Object ?? [:]).values.compactMap { $0 as? String }
        }
    }
    // The pieces of one text, put together again.
    var joined: String { texts.map { $0.replacingOccurrences(of:Self.more,with:"") }.joined() }
    static let more = "The text before this goes on here:\n"      // LiveBrain.goesOn
}

// A typed correction and a background check overlap while preparing their screenshots.
// Use the capture boundary itself so neither order depends on wall clock timing.
@MainActor @Test(arguments:[false,true], [
    "Correction: the build line goes to the Claude Code chat Tandem Test, not to Codex.",
    "Send the build result to Claude Code instead.",
    "Cancel the build watch."
])
func typedRequestOwnsItsTurnDuringWatchCapture(wakeFirst: Bool, words: String) async throws {
    let t = Talk()
    try await t.start()
    let goal = "Send the result when the build finishes"
    try await t.loop.submit("Watch the build for one hour and send the result to Codex.")
    try await t.tasks(["op":"create","goal":goal,"send_to":"Codex"])
    try await t.tasks(["op":"wait","id":"t1","kind":"timed","condition":"Build finished",
                       "check_seconds":30,"deadline_seconds":3600])
    try await t.answer()
    try await t.loop.submit("Also watch Upload and tell me when it is done.")
    try await t.create("Watch Upload")
    try await t.tasks(["op":"wait","id":"t2","kind":"both","condition":"Upload finished","check_seconds":30])
    try await t.answer()
    let deadline = try #require(t.loop.board.items[0].watch?.deadline)
    let before = t.line.creates, priorMessages = t.line.messages.count
    t.settle = {
        t.settle = { true }
        if wakeFirst { try await t.loop.submit(words) }
        else { await t.loop.pump(changed:true,now:t.clock.now) }
        return true
    }
    if wakeFirst { await t.loop.pump(changed:true,now:t.clock.now) }
    else { try await t.loop.submit(words) }
    // A preempted check must not tell the model that no user spoke.
    #expect(Array(t.line.messages.dropFirst(priorMessages)) == [words])
    #expect(t.line.creates == before + 1)
    #expect(!t.brain.hostTurn)
    if words.hasPrefix("Cancel") {
        try await t.tasks(["op":"cancel","id":"t1"])
        #expect(t.loop.board.items[0].state == .cancelled)
    } else {
        try await t.tasks(["op":"list"])
        let result = try await t.tasks(["op":"revise","id":"t1","goal":goal,"send_to":"Claude Code"])
        #expect(result["send_to"] as? String == "Claude Code")
        try await t.tasks(["op":"wait","id":"t1","kind":"timed","condition":"Build finished","check_seconds":30])
        #expect(t.loop.board.items[0].watch?.deadline == deadline)
    }
    try await t.answer()
    let after = t.line.creates
    t.clock.advance(.seconds(11))
    await t.loop.pump(changed:false,now:t.clock.now)
    #expect(t.line.creates == after + 1 && t.brain.hostTurn)
    #expect(t.log.rows.last { $0["type"] as? String == "watch_wake" }?["tasks"] as? [String] == ["t2"])
    try await t.answer("Upload is still running.")
    await t.loop.pump(changed:false,now:t.clock.now)
    #expect(t.line.creates == after + 1)
    try await t.loop.submit("What is on screen?")
    try await t.answer("The status windows.")
    #expect(t.answers.last == "The status windows." && t.unasked.isEmpty)
    await t.finish()
}

// A timer has already advanced its schedule when the typed request preempts
// the screenshot. The unsent check is still due when the user turn finishes.
@MainActor @Test func typedRequestDefersAnUnsentTimedCheckOnce() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Watch Upload every 30 seconds.")
    try await t.create("Watch Upload")
    try await t.tasks(["op":"wait","id":"t1","kind":"timed","condition":"Upload finished","check_seconds":30])
    try await t.answer()
    let before = t.line.creates
    t.settle = {
        t.settle = { true }
        try await t.loop.submit("What time is it?")
        return true
    }
    t.clock.advance(.seconds(30))
    await t.loop.pump(changed:false,now:t.clock.now)
    #expect(t.line.creates == before + 1 && !t.brain.hostTurn)
    try await t.answer("No clock is visible.")
    await t.loop.pump(changed:false,now:t.clock.now)
    #expect(t.line.creates == before + 2 && t.brain.hostTurn)
    if t.brain.hostTurn { try await t.answer("Still running.") }
    await t.loop.pump(changed:false,now:t.clock.now)
    #expect(t.line.creates == before + 2 && t.line.executed.isEmpty)
    await t.finish()
}
