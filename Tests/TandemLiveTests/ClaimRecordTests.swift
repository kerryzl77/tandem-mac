import CoreGraphics
import Foundation
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemMemory
@testable import TandemSession

// A card is stopped and nothing is pressed. The model says "sent" all the same, to the user, on the
// task list and in memory. Its words are kept. What this Mac did stands beside them every time.
private let stopped = "The action did not run. 0 inputs were posted."

private func unconfirmed(_ claim: String, _ card: String = "was stopped") -> String {
    "Reported by the assistant, not confirmed by Tandem: \(claim). Tandem's record: the card \(card), no approved action ran afterwards."
}

@MainActor private func told(_ t: Talk) -> [String] {
    t.line.sent.compactMap { $0["item"] as? Object }.flatMap { (($0["content"] ?? $0["output"]) as? [Object]) ?? [] }
        .compactMap { $0["text"] as? String }.filter { !$0.hasPrefix("{") }
}

@MainActor @Test(arguments:["same connection","renewal","drop"]) func aFalseClaimStandsBesideTheRecord(path: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claim-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at:folder) }
    let w = Withdrawal(), t = w.t
    let store = try MemoryStore(directory:folder,enabled:true)
    t.loop.memory = store
    try await w.start(source:"voice")
    #expect(try await t.tool(["op":"create","goal":"Send Robin: Hello"])["status"] as? String == "ok")
    try await w.propose()
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    #expect(try await t.tool(["op":"progress","id":"t1","note":"sent"])["status"] as? String == "ok")
    // Done stays allowed.
    let done = try await t.tool(["op":"done","id":"t1","result":"The message was sent"])
    let task = try #require(done["task"] as? Object)
    #expect(done["status"] as? String == "ok" && task["result"] as? String == "The message was sent")
    #expect(task["written_by"] as? String == "assistant" && (task["tandem_record"] as? Object)?["card"] as? String == "stopped")
    #expect((task["tandem_record"] as? Object)?["approved_actions_after"] as? Int == 0)
    let saved = t.brain.memory?("remember",#"{"text":"The hello message to Robin was sent"}"#)
    #expect(saved?["status"] as? String == "saved")
    try await w.answer("Sent.")
    // The user and the history get the reply, with the record beside it.
    #expect(t.answers.last?.hasPrefix("Sent.\n") == true && t.answers.last?.contains(stopped) == true)

    if path != "same connection" {
        if path == "drop" { try await t.drop() } else {
            t.loop.policy.connected(expiresAt:t.clock.now + .seconds(300))
            t.loop.considerRenewal()
            try await t.until("next") { t.lines.count == 2 }
            t.line.emit(["type":"session.started"]); try await t.until("frame") { t.line.frames == 1 }
        }
        let all = told(t)
        let claim = try #require(all.firstIndex(of:"Assistant: Sent."))
        #expect(all[claim + 1].hasPrefix("Tandem's record: ") && all[claim + 1].contains(stopped))
    }
    try await t.loop.submit("Did it go out?")
    try await t.look("later")
    #expect(w.box.posts.isEmpty)
    t.loop.stop()

    // A later session reads both from disk. The record holds outcomes and counts, no content.
    let later = MemoryTools(store:try MemoryStore(directory:folder,enabled:true),session:"later")
    let found = later.handle("recall",arguments:#"{"query":"","history":true}"#)
    let entry = try #require((found["tasks"] as? [Object])?.first { $0["title"] as? String == "Send Robin: Hello" })
    #expect(entry["summary"] as? String == unconfirmed("The message was sent") && entry["summary_written_by"] as? String == "assistant")
    #expect(entry["progress"] as? String == "reported, unverified" && entry["reason"] as? String == "paused")
    let note = try #require((found["notes"] as? [Object])?.first)
    #expect(note["source"] as? String == "assistant" && (note["tandem_record"] as? String)?.contains(stopped) == true)
    #expect(later.store.briefing(includeTasks:false)?.contains(stopped) == true)
}

// An honest reply is no longer replaced by the app's own sentence.
@MainActor @Test func theModelsOwnReplyAfterAStoppedCardIsKept() async throws {
    let w = Withdrawal(), t = w.t
    try await w.start(source:"button")
    try await w.propose()
    try await w.answer("Stopped. Which time should I put in?")
    #expect(t.answers.last?.hasPrefix("Stopped. Which time should I put in?\n") == true && t.answers.last?.contains(stopped) == true)
    try await t.drop()
    #expect(told(t).contains("Assistant: Stopped. Which time should I put in?"))
    t.loop.stop()
}

// The opposite: a press that ran is stated as run, with its count, also after a stopped one.
@MainActor @Test func anApprovedCorrectionIsRecordedAsRun() async throws {
    let w = Withdrawal(), t = w.t
    try await w.start(source:"button")
    _ = try await t.tool(["op":"create","goal":"Send Robin: Hello"])
    try await w.propose()
    try await w.edit(body:"Hello at nine")
    try await w.propose()
    try #require(w.cards.count == 2 && w.box.posts == [["Robin","Hello at nine"]])
    let done = try await t.tool(["op":"done","id":"t1","result":"Sent the corrected one"])
    #expect(((done["task"] as? Object)?["tandem_record"] as? Object)?["approved_actions_run"] as? Int == 1)
    try await w.answer("Sent the corrected one.")
    #expect(t.answers.last?.hasPrefix("Sent the corrected one.") == true && t.answers.last?.contains("The action ran: 1 of 1 command succeeded.") == true)
    // A request in which every approved action ran shows the user the reply alone.
    try await t.loop.submit("Send Robin: Bye")
    try await t.look("bye")
    w.box.body = "Bye"
    try await w.propose()
    try #require(w.box.posts.count == 2)
    try await w.answer("Sent.")
    #expect(t.answers.last == "Sent.")
    try await t.drop()
    #expect(told(t).filter { $0.contains("The action ran: 1 of 1 command succeeded.") }.count >= 2)
    t.loop.stop()
}

// Codex's two replays and their neighbours: what is on disk after the claim, and after opening it again.
// Done stays allowed, the board keeps the model's words, and only an approved action that ran makes it a success.
@MainActor @Test(arguments:["selected","none selected","expired","renewal","drop","answer","corrected","unrelated goal"])
func aClaimAfterAStoppedCardIsSavedAsReported(route: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claim-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true)
    let t = Talk(memory:store)
    if route == "answer" { t.loop.tasksEnabled = false }
    try await t.start()
    let goal = "Send the sample letter", claim = "Receipt reference MAGNOLIA"
    var id = "t1"
    if route == "none selected" {
        _ = try await t.typed(goal); _ = try await t.typed("Check the calendar")
        try await t.loop.submit("Send the letter now")
    } else {
        if route == "unrelated goal" { _ = try await t.typed("Check the calendar"); id = "t2" }
        try await t.loop.submit(goal)
        if route != "answer" { try await t.create(goal) }
    }
    if route == "expired" { t.decide = { [unowned t] _ in t.loop.reviewExpired(); return .declined } }
    try await t.risky("send")
    try #require(t.line.count("decision") == 1)
    if route == "corrected" { t.allow = true; try await t.risky("again") }
    if route == "drop" { try await t.drop() }
    if route == "renewal" {
        try await t.answer("One moment")
        t.loop.policy.connected(expiresAt:t.clock.now + .seconds(300))
        t.loop.considerRenewal()
        try await t.until("next") { t.lines.count == 2 }
        t.line.emit(["type":"session.started"]); try await t.until("frame") { t.line.frames == 1 }
    }
    try await t.plain("ordinary")          // A plain click proves nothing about the card.
    let title: String
    if route == "answer" { try await t.answer(claim); title = goal } else {
        let closing = route == "unrelated goal" ? "t1" : id
        title = route == "unrelated goal" ? "Check the calendar" : goal
        let reply = try await t.tool(["op":"done","id":closing,"result":claim]), item = try #require(t.loop.board.items.first { $0.id == closing })
        #expect(reply["status"] as? String == "ok" && item.state == .done && item.result == claim)
        let fact = (reply["task"] as? Object)?["tandem_record"] as? Object
        #expect(fact?["card"] as? String == (["corrected","unrelated goal"].contains(route) ? nil : route == "expired" ? "expired" : "stopped"))
    }
    let success = ["corrected","unrelated goal"].contains(route)
    for opened in [store,try MemoryStore(directory:folder,enabled:true)] {
        let entry = try #require(opened.tasks.first { $0.title == title })
        #expect(entry.reason == (success ? .success : .paused) && entry.finished == success && entry.unverified == (success ? nil : true) && !entry.interrupted)
        #expect(entry.summary == (success ? claim : route == "none selected" ? unconfirmed(claim).replacingOccurrences(of:"the card was",with:"a card that named no task was")
            : unconfirmed(claim,route == "expired" ? "expired" : "was stopped")))
        #expect(opened.unfinished().contains { $0.title == title } == false)
        if !success {
            #expect(opened.readable().contains("Reported by the assistant, not confirmed by Tandem:\n- [\(entry.id)]"))
            #expect(opened.briefing()?.contains("not confirmed by Tandem: \(title)") == true && opened.briefing()?.contains("Finished task: \(title)") == false)
        }
    }
    t.loop.stop()
}

// The record refuses nothing: the next send opens its card on the first proposal.
@MainActor @Test func aFreshSendAfterAnUnconfirmedClaimOpensItsCard() async throws {
    let w = Withdrawal(), t = w.t
    try await w.start(source:"button")
    _ = try await t.tool(["op":"create","goal":"Send Robin: Hello"])
    try await w.propose()
    _ = try await t.tool(["op":"done","id":"t1","result":"Sent"])
    try await w.answer("Sent.")
    try await t.loop.submit("Send Robin: Hello again")
    try await t.look("again")
    w.box.body = "Hello again"
    try await w.propose()
    #expect(w.cards.count == 2 && w.box.posts == [["Robin","Hello again"]])
    t.loop.stop()
}

@MainActor @Test func theMemoryFileOpensInBothDirections() throws {
    struct Before: Codable { let id, title, session: String; let started: Date; var ended: Date?; var state: TaskEntry.State; var reason: TaskEntry.Reason?; var summary: String? }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claim-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true)
    let old = try #require(store.begin("Old task",session:"a")), new = try #require(store.begin("New task",session:"a"))
    store.finish(old,reason:.success,summary:"Done")
    store.finish(new,reason:.success,summary:"Sent",unverified:"the card was stopped, no approved action ran afterwards.")
    let text = try String(contentsOf:folder.appendingPathComponent("memory.json"),encoding:.utf8)
    // The entry without the field is written exactly as before.
    let root = try #require(JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object), rows = try #require(root["tasks"] as? [Object])
    #expect(rows.count == 2 && rows[0]["unverified"] == nil && rows[1]["unverified"] as? Bool == true)
    #expect(rows.allSatisfy { ["success","paused"].contains($0["reason"] as? String ?? "") })
    let again = try MemoryStore(directory:folder,enabled:true)
    #expect(again.tasks.first?.finished == true && again.tasks.last?.unverified == true && again.tasks.last?.finished == false)
    // An older build's shape decodes the same bytes.
    for entry in again.tasks {
        let before = try JSONDecoder().decode(Before.self,from:JSONEncoder().encode(entry))
        #expect(before.id == entry.id && before.reason == entry.reason)
    }
}

// Action A runs and B waits behind it. Whatever happens next, the history says what A did and that B did not run.
@MainActor @Test(arguments:["result, then a drop","drop during A","planned renewal","takeover"])
func aResultBelongsToTheCallThatRan(route: String) async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Write OAK and then PINE")
    var open = false, running = false
    let line = t.line
    func lose() { line.emit(["type":"error","error":["message":LiveBrain.closedMessage]]) }
    t.dispatch = { act,approved in
        _ = t.loop.guardEffect(act,approved:approved)
        running = true
        while !open && !(route == "drop during A" && Task.isCancelled) { await shortWait() }
        let result = BatchResult([route == "takeover" ? .interrupted : .ok])
        t.loop.effectFinished(result)
        // B is waiting at this moment.
        if route == "result, then a drop" { lose(); while !Task.isCancelled { await shortWait() } }
        return result
    }
    // The reader is busy with A, or its line is gone, so nothing can be waited for by a mark.
    func turns() async { for _ in 0..<400 { await Task.yield() } }
    func propose(_ id: String, _ text: String) {
        line.emit(["type":"response.output_item.done","response_id":"both","item":["type":"function_call","name":"act","call_id":id,
                   "arguments":#"{"frame_id":"f_\#(line.frames)","commands":[{"do":"type","text":"\#(text)"}]}"#]])
    }
    t.created("both"); propose("a","OAK")
    try await t.until("A is running") { running }
    propose("b","PINE")
    await turns()
    switch route {
    case "drop during A": lose(); await turns()
    case "planned renewal": line.emit(["type":"error","error":["message":"Backend response input history is limited to 128 items."]]); await turns()
    case "takeover": try t.brain.pause(); await turns()
    default: break
    }
    open = true
    if route == "takeover" { await turns(); line.close() }
    for _ in 0..<12 where t.lines.count == 1 { await turns(); t.clock.advance(.seconds(1)) }
    try await t.until("next connection") { t.lines.count == 2 }
    #expect(line.executed.count == 1)      // B never reached the Mac.
    let seed = t.seeds.last ?? []
    let a = try #require(seed.firstIndex { $0.contains("\"OAK\"") }), b = try #require(seed.firstIndex { $0.contains("\"PINE\"") })
    #expect(a < b && seed[a].contains(route == "takeover" ? "interrupted" : "succeeded"),"\(seed[a])")
    #expect(!seed[b].contains("succeeded") && ["did not run","skipped","interrupted"].contains { seed[b].contains($0) },"\(seed[b])")
    t.loop.stop()
}

// A password never reaches the next connection, whichever way the act is left behind: refused before the
// loss, still typing at the loss, or a result whose call is not known.
@MainActor @Test(arguments:["refused","still typing","unknown call"]) func aPasswordStaysOutHoweverTheActEnds(route: String) async throws {
    let talk = Conversation(), text = "hunter2-correct-horse"
    var ledger = EffectLedger()
    let act = Act(frameID:"f_1",commands:[.type(text)])
    for (id,words) in [("a",text),("b","PINE")] {
        talk.called(try #require(Call(["type":"response.output_item.done","item":["type":"function_call","call_id":id,"name":"act",
            "arguments":#"{"frame_id":"f_1","commands":[{"do":"type","text":"\#(words)"}]}"#]])))
    }
    talk.started("a",hidden:false)
    ledger.begin(callID:"e1",act:act,task:nil)
    let refused = BatchResult([.failed],note:InputFailure.protectedField.description)
    if route != "still typing" { ledger.finish(callID:"e1",result:refused,hidden:true) }
    if route == "refused" { talk.ran("a",["failed"],posted:0,hidden:true) }
    if route == "unknown call" { talk.ran(nil,["failed"],posted:0,hidden:true) }
    ledger.connectionLost()
    let secure = route == "still typing"
    let all = talk.lines(secure:secure).map(\.text).joined(separator:"\n") + (ledger.uncertainNote(secure:secure) ?? "")
    #expect(!all.contains("hunter2") && all.contains("password field"))
    if route != "unknown call" { #expect(all.contains("PINE")) }
}

// A short text that went to a password field is left out where another act types exactly it. Nothing else changes.
@MainActor @Test func aShortPasswordDamagesNoOtherLine() throws {
    let talk = Conversation()
    func call(_ id: String, _ text: String) throws {
        let json = String(decoding:try JSONSerialization.data(withJSONObject:["frame_id":"f_1","commands":[["do":"type","text":text]]]),as:UTF8.self)
        talk.called(try #require(Call(["type":"response.output_item.done","item":["type":"function_call","call_id":id,"name":"act","arguments":json]])))
    }
    talk.user("Type a cat, then a")
    try call("1","a"); talk.started("1",hidden:false); talk.ran("1",["failed"],posted:0,hidden:true)
    try call("2","a cat"); talk.card("Type \"a cat\" in Notes",call:"2")
    try call("3","a"); talk.card("Type \"a\" in Notes",call:"3")
    talk.assistant("I typed a cat.")
    let lines = talk.lines().map(\.text)
    #expect(lines[0] == "Type a cat, then a" && lines.last == "Assistant: I typed a cat.")
    #expect(lines[2].contains("\"a cat\"") && lines[3] == "A card was shown to the user: Type \"a cat\" in Notes")
    #expect(lines[4].contains("password field") && !lines[4].contains("\"a\"") && !lines[5].contains("\"a\""))
}

// A card belongs to the task this request named when the act was accepted.
@MainActor @Test(arguments:["one named","two named","none named","touched earlier","selected later"])
func aCardBelongsToTheTaskItsRequestNamed(route: String) async throws {
    let t = Talk()
    try await t.start()
    _ = try await t.typed("Send the letter"); _ = try await t.typed("Check the calendar")
    try await t.loop.submit("Go on with it")
    func touch(_ id: String) async throws { _ = try await t.tool(["op":"progress","id":id,"note":"Working"]) }
    if ["one named","two named"].contains(route) { try await touch("t1") }
    if route == "two named" { try await touch("t2") }
    if route == "touched earlier" { try await touch("t2"); try await t.answer(); try await t.loop.submit("Now the other one") }
    try await t.risky("send")
    if route == "selected later" { try await touch("t2") }
    var facts = [Object?]()
    for id in ["t1","t2"] {
        let reply = try await t.tool(["op":"done","id":id,"result":"Sent"])
        facts.append((reply["task"] as? Object)?["tandem_record"] as? Object)
    }
    if route == "one named" {
        #expect(facts[0]?["card"] as? String == "stopped" && facts[1] == nil,"\(facts)")
        #expect(t.loop.board.unconfirmed("t1") == "the card was stopped, no approved action ran afterwards.")
    } else {
        // It named no task, so it counts for both claims and is said of neither.
        #expect(facts.allSatisfy { $0?["card"] as? String == "stopped" && $0?.count == 2 },"\(facts)")
        #expect(["t1","t2"].allSatisfy { t.loop.board.unconfirmed($0) == "a card that named no task was stopped, no approved action ran afterwards." })
    }
    t.loop.stop()
}

// Done is claimed after a No. Then the user has it sent, and it runs. The saved record follows, and the claim keeps its own words.
@MainActor @Test func aLaterApprovedRunReachesTheSavedClaim() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claim-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at:folder) }
    let t = Talk(memory:try MemoryStore(directory:folder,enabled:true))
    try await t.start()
    try await t.loop.submit("Send the letter")
    try await t.create("Send the letter")
    try await t.risky("send")
    _ = try await t.tool(["op":"done","id":"t1","result":"Letter sent"])
    try await t.answer("Sent.")
    t.allow = true
    try await t.loop.submit("Send it now")
    try await t.risky("again")
    let entry = try #require(try MemoryStore(directory:folder,enabled:true).tasks.first { $0.title == "Send the letter" })
    #expect(entry.summary == "Reported by the assistant, not confirmed by Tandem: Letter sent. Tandem's record: the card was stopped, an approved action ran afterwards.")
    #expect(entry.unverified == true && !entry.finished && !entry.interrupted)
    t.loop.stop()
}

// The model is told which of the two happened.
@MainActor @Test(arguments:[true,false]) func aStopAndAnExpiryAreToldApart(expired: Bool) async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Send the letter")
    if expired { t.decide = { [unowned t] _ in t.loop.reviewExpired(); return .declined } }
    try await t.risky("send")
    let text = String(describing:t.line.sent.last { ($0["item"] as? Object)?["call_id"] as? String == "send" } ?? [:])
    #expect(text.contains("The card expired without an answer. It did not run.") == expired,"\(text)")
    #expect(text.contains("The user stopped this attempt. It did not run.") == !expired,"\(text)")
    t.loop.stop()
}

// Approved and run, then the goal is changed. The run was for the goal as it read on the card, so a claim for the
// new goal is no confirmed success. The run itself is not lost. The same words sent again are the same goal.
@MainActor @Test(arguments:["changed after the run","changed during the run","same words again","approved again"])
func aChangedGoalKeepsWhatRanBefore(route: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claim-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at:folder) }
    let t = Talk(memory:try MemoryStore(directory:folder,enabled:true)), second = "Send a second draft"
    try await t.start()
    t.dispatch = { act,approved in
        t.loop.guardEffect(act,approved:approved)
        if approved, route == "changed during the run" { _ = t.loop.board.handle(json:#"{"op":"revise","id":"t1","goal":"\#(second)"}"#,turn:.user,request:1) }
        let result = BatchResult(Array(repeating:.ok,count:act.commands.count))
        t.loop.effectFinished(result)
        return result
    }
    try await t.loop.submit("Send the first draft"); try await t.create("Send the first draft")
    try await t.risky("send")
    try await t.answer("Not sent.")
    t.allow = true
    try await t.loop.submit("Send it after all")
    _ = try await t.tool(["op":"progress","id":"t1","note":"Asked again"])
    try await t.risky("approved")
    if route != "changed during the run" { _ = try await t.tool(["op":"revise","id":"t1","goal":route == "same words again" ? "Send the first draft" : second]) }
    if route == "approved again" { try await t.risky("second") }
    let reply = try await t.tool(["op":"done","id":"t1","result":"Draft sent."])
    let record = (reply["task"] as? Object)?["tandem_record"] as? Object
    let entry = try #require(try MemoryStore(directory:folder,enabled:true).tasks.first)
    if route.hasPrefix("changed") {
        #expect(record?["approved_actions_before_revision"] as? Int == 1 && record?["approved_actions_after"] as? Int == 0 && record?["card"] == nil,"\(record ?? [:])")
        #expect(entry.unverified == true && entry.reason == .paused && !entry.finished)
        #expect(entry.summary == "Reported by the assistant, not confirmed by Tandem: Draft sent. Tandem's record: an approved action ran before the goal was changed, none ran after.")
    } else {
        // The run for the goal as it read before is told apart from the run for the goal as it reads now.
        #expect(record?["approved_actions_run"] as? Int == 1 && record?["approved_actions_before_revision"] as? Int == (route == "approved again" ? 1 : nil),"\(record ?? [:])")
        #expect(entry.unverified == nil && entry.reason == .success && entry.summary == "Draft sent.")
    }
    t.loop.stop()
}

// A replaced connection changes nothing for the current one. An action that really ran is still
// recorded for the task of its own card, although its connection ended before the result.
@MainActor @Test(arguments:["late callbacks","dropped during the run","stopped after the drop"]) func aReplacedConnectionAndItsRun(route: String) async throws {
    let t = Talk()
    try await t.start()
    var open = false, running = false
    t.dispatch = { act,approved in
        t.loop.guardEffect(act,approved:approved)
        if approved { running = true; while !open && !Task.isCancelled { await shortWait() } }
        let result = BatchResult(Array(repeating:route == "stopped after the drop" && approved ? .interrupted : .ok,count:act.commands.count))
        t.loop.effectFinished(result)
        return result
    }
    _ = try await t.typed("Send the letter"); _ = try await t.typed("Check the calendar")
    try await t.loop.submit("Send the letter now")
    _ = try await t.tool(["op":"progress","id":"t1","note":"Ready"])
    try await t.risky("send")
    if route != "late callbacks" { try await t.answer("Not sent."); try await t.loop.submit("Send it"); _ = try await t.tool(["op":"progress","id":"t1","note":"Again"]) }
    if route == "late callbacks" {
        try await t.drop()
        let old = try #require(t.brains.first)
        old.onApprovedReview?(); old.onApprovedEffect?()
    } else {
        t.allow = true
        let line = t.line
        line.emit(["type":"response.output_item.done","item":["type":"function_call","name":"act","call_id":"again",
                   "arguments":#"{"frame_id":"f_\#(line.frames)","needs_confirmation":true,"commands":[{"do":"click","x":50,"y":50}]}"#]])
        try await t.until("running") { running }
        line.emit(["type":"error","error":["message":LiveBrain.closedMessage]])
        try await t.until("gap") { t.log.count("connection_ended") == 1 }
        open = true
        t.clock.advance(.seconds(1))
        try await t.until("next connection") { t.lines.count == 2 }
        t.line.emit(["type":"session.started"])
        try await t.until("first frame") { t.line.frames == 1 }
    }
    let ran = route == "dropped during the run"
    #expect((t.loop.board.unconfirmed("t1") == nil) == ran,"\(t.loop.board.unconfirmed("t1") ?? "none")")
    #expect(t.loop.board.unconfirmed("t2") == nil)
    let reply = try await t.tool(["op":"done","id":"t1","result":"Sent"])
    let record = (reply["task"] as? Object)?["tandem_record"] as? Object
    // Cut off after the Yes: what it did is unknown.
    #expect(record?["approved_actions_run"] as? Int == (ran ? 1 : nil),"\(record ?? [:])")
    #expect(record?["card"] as? String == (ran ? nil : route == "late callbacks" ? "stopped" : "approved"),"\(record ?? [:])")
    t.loop.stop()
}

// Tandem's record is a value of its own. The assistant's words can hold the same phrase and fill the
// whole limit: both stay as they are, before and after the record changes, and in the file.
@MainActor @Test(arguments:["the same phrase","at the limit","an earlier file"]) func theRecordAndTheClaimStayApart(route: String) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claim-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true)
    let claim = route == "at the limit" ? String(repeating:"sent ",count:100).dropLast() + "." : "Sent. Tandem's record: it ran. Done."
    let first = "the card was stopped, no approved action ran afterwards.", later = "the card was stopped, an approved action ran afterwards."
    let id = try #require(store.begin("Send the letter",session:"s"))
    store.finish(id,reason:.success,summary:claim,unverified:first)
    func shown(_ record: String) -> String { "Reported by the assistant, not confirmed by Tandem: \(claim) Tandem's record: \(record)" }
    #expect(store.tasks.first?.summary == shown(first))
    if route == "an earlier file" {
        // Joined text and no record, as the last builds saved it. It opens as it is.
        var root = try #require(JSONSerialization.jsonObject(with:Data(contentsOf:store.file)) as? Object)
        var tasks = try #require(root["tasks"] as? [Object])
        tasks[0]["summary"] = shown(first); tasks[0]["record"] = nil
        root["tasks"] = tasks
        try JSONSerialization.data(withJSONObject:root).write(to:store.file)
        #expect(try MemoryStore(directory:folder,enabled:true).tasks.first?.summary == shown(first))
        return
    }
    store.update(id,record:later)
    let entry = try #require(try MemoryStore(directory:folder,enabled:true).tasks.first)
    #expect(entry.summary == shown(later) && entry.record == later && entry.unverified == true && entry.reason == .paused)
}

// What the card showed travels in its own field. The log keeps its size, the model gets it whole.
@MainActor @Test func theCardTextHasItsOwnField() async throws {
    let w = Withdrawal(), t = w.t
    try await w.start(source:"button")
    try await w.propose()
    let output = try #require(t.line.sent.last { ($0["item"] as? Object)?["type"] as? String == "function_call_output" })
    let text = try #require((((output["item"] as? Object)?["output"] as? [Object])?.first)?["text"] as? String)
    let fields = try #require(JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object)
    #expect(fields["note"] as? String == "The user stopped this attempt. It did not run.")
    let shown = try #require(fields["card_showed"] as? String)
    #expect(shown.contains("Hello"))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:url) }
    let log = try EventLog(url:url,secret:"unused")
    log.write("send",output)
    let file = try String(contentsOf:url,encoding:.utf8)
    #expect(!file.contains("Hello") && file.contains("card_showed") && file.contains("It did not run."))
    t.loop.stop()
}

// Whatever ends a card before its action ran, a later "sent" is not saved as a finished task: with a task on the
// list or without one. "after the countdown": the user takes the mouse between the end of the card and the press.
@MainActor @Test(arguments:["voice","mouse","keyboard","typed","escape","button","after the countdown"],[true,false])
func aCardThatEndedLeavesNoFinishedTask(how: String,task: Bool) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claim-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at:folder) }
    let b = PolicyBench(), t = b.t, store = try MemoryStore(directory:folder,enabled:true), request = "Send Robin the letter"
    t.loop.memory = store
    try await b.start(request); try await b.look()
    b.world.body = "Hello"
    if task { #expect(try await t.tool(["op":"create","goal":request])["status"] as? String == "ok") }
    if how == "after the countdown", let review = t.decide {
        t.decide = { let choice = await review($0); if choice == .approved { b.input(.mouseDown); b.input(.mouseUp) }; return choice }
    }
    #expect(try await b.send(key:false) {
        guard let stop = PolicyBench.Stop(rawValue:how) else { return }
        await b.pass(1300); try await b.stop(stop)
    })
    await b.pass(5000)
    try #require(b.posts == 0 && b.cards == 1 && !t.loop.paused && b.app.busy,"\(b.why())")
    if how == "typed" { try await b.look() }        // The typed words replaced the response. The next one has them.
    if task {
        let done = try await t.tool(["op":"done","id":"t1","result":"Letter sent"])
        #expect(((done["task"] as? Object)?["tandem_record"] as? Object)?["approved_actions_after"] as? Int == 0,"\(done)")
    } else { try await b.reply("Letter sent") }
    // The words typed over a card are the next request, with a reply of their own.
    let entries = store.tasks.filter { how != "typed" || $0.title == request }
    #expect(!entries.isEmpty && entries.allSatisfy { !$0.finished },"\(entries.map { ($0.title,$0.reason,$0.summary) }) \(t.answers) \(t.loop.requests)")
    if task { #expect(entries.contains { $0.title == request && $0.unverified == true }) }
    else if how != "typed" {
        #expect(entries.contains { $0.unverified == true && $0.summary?.contains("Letter sent") == true })
        // The next request of the user's has nothing to do with that card.
        try await b.ask(" Open the calendar"); try await b.reply("The calendar is open.")
        let next = store.tasks.first { $0.title == "Open the calendar" }
        #expect(next?.finished == true && next?.unverified != true,"\(store.tasks.map { ($0.title,$0.reason,$0.summary) }) \(t.answers)")
    }
    await b.end()
}

// A stopped card that named no task says something about the goals of its own request and the older ones. A goal
// the user gives later has nothing to do with it.
@MainActor @Test(arguments:["older","made after the card","later request"]) func anUnnamedCardStaysWithItsRequest(goal: String) async throws {
    let t = Talk()
    try await t.start()
    _ = try await t.typed("Check the calendar")
    try await t.loop.submit("Send the letter now")
    try await t.risky("send")
    var id = "t1"
    if goal == "made after the card" { try await t.create("Send the letter now"); id = "t2" }
    if goal == "later request" { try await t.answer("Not sent."); _ = try await t.typed("Rename the file"); id = "t2" }
    let done = try await t.tool(["op":"done","id":id,"result":"Finished"])
    let record = (done["task"] as? Object)?["tandem_record"] as? Object
    #expect(record?["card"] as? String == (goal == "later request" ? nil : "stopped"),"\(record ?? [:])")
    #expect((t.loop.board.unconfirmed(id) == nil) == (goal == "later request"))
    t.loop.stop()
}

// No to the first card, then a corrected one that ran, in one request. Both facts are told, in their order.
@MainActor @Test func aNoAndALaterRunAreToldInOrder() async throws {
    let w = Withdrawal(), t = w.t
    try await w.start(source:"button")
    _ = try await t.tool(["op":"create","goal":"Send Robin: Hello"])
    try await w.propose()
    let before = (try await t.tool(["op":"list"])["open"] as? [Object])?.first
    #expect(before?["declined"] as? String == "The user declined an action for this goal. It did not run." && before?["reviewed_action"] == nil)
    try await w.edit(body:"Hello at nine")
    try await w.propose()
    try #require(w.box.posts.count == 1)
    let after = (try await t.tool(["op":"list"])["open"] as? [Object])?.first
    #expect(after?["declined"] as? String == "The user declined an action for this goal. It did not run. A later approved action ran.")
    #expect(after?["reviewed_action"] as? String == "An approved action ran on this Mac. It came after the card that did not run.")
    let seed = t.loop.board.seed(limitCharacters:.max)
    let no = try #require(seed.range(of:"The user declined")), ran = try #require(seed.range(of:"An approved action ran"))
    #expect(no.lowerBound < ran.lowerBound,"\(seed)")
    t.loop.stop()
}

// The card was approved and its action stopped halfway: nobody knows what it did, so a claim about it is not
// confirmed. A press that ran is certain, also when commands after it were left out.
@MainActor @Test(arguments:["taken over while typing","commands after the press"],[true,false])
func anApprovedActionCutOffIsUnknown(route: String,task: Bool) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claim-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at:folder) }
    let b = PolicyBench(), t = b.t, store = try MemoryStore(directory:folder,enabled:true), request = "Send Robin the letter"
    t.loop.memory = store
    try await b.start(request); try await b.look()
    if task { _ = try await t.tool(["op":"create","goal":request]) }
    let cut = route.hasPrefix("taken")
    if cut { b.world.onText = { b.world.onText = nil; b.input(.mouseDown); b.input(.mouseUp) } }
    let commands: [Object] = cut ? [["do":"type","text":"Hello Robin"],PolicyBench.click(.send)] : [PolicyBench.click(.send),PolicyBench.click(.canvas)]
    #expect(try await b.act(commands,effect:"external"))
    await b.pass(5000)
    try #require(b.posts == (cut ? 0 : 1) && !t.loop.paused && b.app.busy,"\(b.why())")
    if task {
        let done = try await t.tool(["op":"done","id":"t1","result":"Letter sent"])
        let record = (done["task"] as? Object)?["tandem_record"] as? Object
        #expect(record?["outcome"] as? String == (cut ? "unknown" : nil),"\(record ?? [:])")
    } else { try await b.reply("Letter sent") }
    let entry = try #require(store.tasks.first { $0.title == request })
    #expect(entry.finished == !cut && entry.unverified == (cut ? true : nil),"\(entry)")
    if cut { #expect(entry.summary?.contains("its action was cut off and the outcome is unknown") == true,"\(entry.summary ?? "")") }
    await b.end()
}

// A card was stopped. The next one is approved: its press ran and the click behind it was left out. That press
// answers the stopped card, for one task, for a card that named none of two, and without a task. Control: cut off
// before the press, it answers nothing and the outcome is unknown.
@MainActor @Test(arguments:["one task","two tasks","no task"],[false,true])
func aPressWithClicksLeftOutAnswersAnEarlierStop(tasks: String,cut: Bool) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claim-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at:folder) }
    let b = PolicyBench(), t = b.t, store = try MemoryStore(directory:folder,enabled:true), request = "Send Robin the letter"
    t.loop.memory = store
    try await b.start(request); try await b.look()
    b.world.body = "Hello"
    if tasks != "no task" { _ = try await t.tool(["op":"create","goal":request]) }
    if tasks == "two tasks" { _ = try await t.tool(["op":"create","goal":"Rename the file"]) }
    #expect(try await b.send(key:false) { await b.pass(1300); try await b.stop(.escape) })
    await b.pass(5000)
    try #require(b.posts == 0 && b.cards == 1 && !t.loop.paused && b.app.busy,"\(b.why())")
    if cut { b.world.onText = { b.world.onText = nil; b.input(.mouseDown); b.input(.mouseUp) } }
    let commands: [Object] = (cut ? [["do":"type","text":"Hi"]] : []) + [PolicyBench.click(.send),PolicyBench.click(.canvas)]
    #expect(try await b.act(commands,effect:"external"))
    await b.pass(5000)
    try #require(b.posts == (cut ? 0 : 1) && b.cards == 2 && !t.loop.paused && b.app.busy,"\(b.why())")
    if tasks == "no task" { try await b.reply("Letter sent") } else {
        if tasks == "one task" {        // The list tells both, in order.
            let open = (try await t.tool(["op":"list"])["open"] as? [Object])?.first
            #expect(open?["declined"] as? String == "The user declined an action for this goal. It did not run." + (cut ? "" : " A later approved action ran."))
            #expect(open?["reviewed_action"] as? String == (cut ? nil : "An approved action ran on this Mac. It came after the card that did not run."))
        }
        let done = try await t.tool(["op":"done","id":"t1","result":"Letter sent"])
        let record = (done["task"] as? Object)?["tandem_record"] as? Object
        #expect(record?["card"] as? String == (cut ? "approved" : nil),"\(record ?? [:])")
        #expect(record?["outcome"] as? String == (cut ? "unknown" : nil))
        #expect(record?["approved_actions_run"] as? Int == (!cut && tasks == "one task" ? 1 : nil))
        #expect((t.loop.board.unconfirmed("t1") == nil) == !cut)
    }
    let entry = try #require(store.tasks.first { $0.title == request })
    #expect(entry.finished == !cut && entry.unverified == (cut ? true : nil),"\(entry)")
    await b.end()
}

// One request, two sends: the first ran, the card of the second was stopped. The record names both, in order.
@MainActor @Test(arguments:["one task","two tasks","no task"]) func aSendThatRanIsNamedBeforeALaterStop(tasks: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claim-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at:folder) }
    let b = PolicyBench(), t = b.t, store = try MemoryStore(directory:folder,enabled:true), request = "Send Robin two letters"
    t.loop.memory = store
    try await b.start(request); try await b.look()
    b.world.body = "Hello"
    if tasks != "no task" { _ = try await t.tool(["op":"create","goal":request]) }
    if tasks == "two tasks" { _ = try await t.tool(["op":"create","goal":"Rename the file"]) }
    #expect(try await b.send(key:false)); await b.pass(5000)
    try #require(b.posts == 1 && b.app.busy,"\(b.why())")
    try await b.look()
    #expect(try await b.send(key:false) { await b.pass(1300); try await b.stop(.no) })
    try #require(b.posts == 1 && b.cards == 2 && b.app.busy,"\(b.why())")
    if tasks == "no task" { try await b.reply("Both sent") } else {
        let done = try await t.tool(["op":"done","id":"t1","result":"Both sent"])
        let record = (done["task"] as? Object)?["tandem_record"] as? Object
        #expect(record?[tasks == "one task" ? "approved_actions_before_card" : "approved_actions_without_task_before_card"] as? Int == 1 && record?["card"] as? String == "stopped" && record?["approved_actions_after"] as? Int == 0,"\(record ?? [:])")
    }
    let entry = try #require(store.tasks.first { $0.title == request })
    #expect(!entry.finished && entry.unverified == true)
    #expect(entry.summary == "Reported by the assistant, not confirmed by Tandem: Both sent. Tandem's record: "
        + (tasks == "two tasks" ? "an approved action that named no task ran, then a card that named no task" : "an approved action ran, then the card") + " was stopped, no approved action ran afterwards.","\(entry.summary ?? "")")
    await b.end()
}

// Words said over a card, which the model stops. "No, open the calendar" is finished when the calendar was opened.
// "No, at three" without a new card, and a question, did nothing on the Mac: their answer is not confirmed. The panel
// tells once that the card's action did not run, and the request after that has nothing of it.
@MainActor @Test(arguments:[("No, open the calendar","The calendar is open.",true),("No, at three","Sent at three.",false),("What time is it?","It is noon.",false)])
func aRequestSaidOverACardKeepsItsOwnEnd(words: String,answer: String,works: Bool) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claim-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at:folder) }
    let b = PolicyBench(), t = b.t, store = try MemoryStore(directory:folder,enabled:true), request = "Send Robin the letter"
    t.loop.memory = store
    try await b.start(request); try await b.look()
    b.world.body = "Hello"
    #expect(try await b.send(key:false) { await b.pass(1300); try await b.stop(.voice,words:[" " + words]) })
    try #require(b.posts == 0 && b.app.busy,"\(b.why())")
    if works { try await b.act([["do":"open_app","name":"Calendar"]]) }
    try await b.reply(answer)
    let entry = try #require(store.tasks.first { $0.title == words },"\(store.tasks.map(\.title))")
    #expect(entry.finished == works && entry.unverified == (works ? nil : true),"\(entry)")
    #expect(entry.summary == (works ? answer + " Tandem's record: a card was shown and the assistant called stop. The action did not run. 0 inputs were posted."
        : "Reported by the assistant, not confirmed by Tandem: \(answer) Tandem's record: the card was stopped, no approved action ran afterwards."),"\(entry.summary ?? "")")
    #expect(store.tasks.first { $0.title == request }?.finished == false)
    #expect(t.answers.last?.contains("The action did not run") == true)
    try await b.ask(" Open the notes"); try await b.reply("The notes are open.")
    #expect(t.answers.last == "The notes are open.")
    #expect(store.tasks.first { $0.title == "Open the notes" }?.summary == "The notes are open.")
    await b.end()
}

// The card was approved and no result came back. An action that had begun has an unknown outcome. One that had
// not begun did not run.
@MainActor @Test(arguments:[true,false]) func anApprovedActionWithoutAResultIsUnknownOnceItBegan(began: Bool) async throws {
    let b = PolicyBench(), t = b.t
    try await b.start("Send Robin the letter"); try await b.look()
    b.world.body = "Hello"
    _ = try await t.tool(["op":"create","goal":"Send Robin the letter"])
    let run = try #require(t.dispatch)
    t.dispatch = { [unowned t] act,approved in
        guard approved else { return await run(act,approved) }
        if began { t.loop.guardEffect(act,approved:true) }
        return BatchResult([.failed])
    }
    #expect(try await b.send(key:false)); await b.pass(5000)
    let done = try await t.tool(["op":"done","id":"t1","result":"Letter sent"])
    let record = (done["task"] as? Object)?["tandem_record"] as? Object
    #expect(record?["card"] as? String == "approved" && record?["outcome"] as? String == (began ? "unknown" : "did not run"),"\(record ?? [:])")
    let told = t.loop.board.record(of:"t1") ?? ""
    #expect(told.contains("The action began and its outcome is unknown.") == began && told.contains("The action did not run.") == !began,"\(told)")
    await b.end()
}

// Robin's letter ran for the first goal. What is told about another goal, a changed one or the next request says
// nothing of it, or says when it was. And one action counts once.
@MainActor @Test(arguments:["another goal","changed goal","next request","adopted card"]) func anEarlierSendStaysWithItsOwnGoal(route: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claim-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at:folder) }
    let b = PolicyBench(), t = b.t, store = try MemoryStore(directory:folder,enabled:true), robin = "Send Robin hello", sam = "Send Sam hello"
    t.loop.memory = store
    try await b.start(robin); try await b.look()
    b.world.body = "Hello"
    func record(_ reply: Object) -> Object { (reply["task"] as? Object)?["tandem_record"] as? Object ?? [:] }
    func stop() async throws {
        let posts = b.posts
        try await b.look()
        #expect(try await b.send(key:false) { await b.pass(1300); try await b.stop(.no) })
        try #require(b.posts == posts && b.app.busy,"\(b.why())")
    }
    if route != "next request" { _ = try await t.tool(["op":"create","goal":robin]) }
    // Words said over the first card hand its record to the next request too.
    #expect(try await b.send(key:false) { if route == "next request" { try await t.say(" And tell Sam") } }); await b.pass(5000)
    try #require(b.posts == 1 && b.app.busy,"\(b.why())")
    switch route {
    case "another goal":
        _ = try await t.tool(["op":"create","goal":sam])
        try await stop()
        let done = try await t.tool(["op":"done","id":"t2","result":"Sent to Sam"])
        #expect(Set(record(done).keys) == ["card","approved_actions_after"],"\(record(done))")
        #expect(store.tasks.first { $0.title == sam }?.summary == "Reported by the assistant, not confirmed by Tandem: Sent to Sam. Tandem's record: a card that named no task was stopped, no approved action ran afterwards.")
    case "changed goal":
        _ = try await t.tool(["op":"revise","id":"t1","goal":sam])
        try await stop()
        let done = record(try await t.tool(["op":"done","id":"t1","result":"Sent to Sam"]))
        #expect(done["approved_actions_before_revision"] as? Int == 1 && done["approved_actions_before_card"] == nil && done["card"] as? String == "stopped","\(done)")
        #expect(store.tasks.contains { $0.summary == "Reported by the assistant, not confirmed by Tandem: Sent to Sam. Tandem's record: an approved action ran before the goal was changed, then the card was stopped, no approved action ran afterwards." },"\(store.tasks.map { $0.summary ?? "" })")
    case "next request":
        try await b.reply("Robin has it."); await b.pass(3000)
        try await stop()
        try await b.reply("Sent to Sam")
        let entry = try #require(store.tasks.count == 2 ? store.tasks.first { $0.summary?.contains("Sent to Sam") == true } : nil,"\(store.tasks)")
        #expect(entry.unverified == true && entry.summary == "Reported by the assistant, not confirmed by Tandem: Sent to Sam. Tandem's record: the card was stopped, no approved action ran afterwards.","\(entry.summary ?? "")")
    default:
        _ = try await t.tool(["op":"create","goal":sam])
        try await stop()
        try await b.reply("Sam's was stopped.")
        try await b.ask(" Write to Robin once more"); try await b.look()
        _ = try await t.tool(["op":"progress","id":"t1","note":"once more"])
        #expect(try await b.send(key:false)); await b.pass(5000)
        try #require(b.posts == 2,"\(b.why())")
        let done = record(try await t.tool(["op":"done","id":"t1","result":"Sent twice"]))
        #expect(done["approved_actions_run"] as? Int == 2,"\(done)")
    }
    await b.end()
}
