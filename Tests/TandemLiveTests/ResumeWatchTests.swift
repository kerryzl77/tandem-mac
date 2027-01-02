import ClockSupport
import Foundation
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemMemory
@testable import TandemSession

// Spec 8.2 and 2.2. Two watches, the session ends, the app starts again, and the user asks for one of them.
// The scripted model only uses what the tools give back. Every text is made up.

@MainActor private final class Calendar { var time = Date(timeIntervalSince1970:1_800_000_000) }

@MainActor private func memory(_ folder: URL,_ clock: ManualClock,_ calendar: Calendar) throws -> MemoryStore {
    let start = clock.now, base = calendar.time
    return try MemoryStore(directory:folder,enabled:true,now:{ MainActor.assumeIsolated { base + (clock.now - start) / .seconds(1) } })
}
// The task list reads the same calendar as memory.
@MainActor private func remember(_ t: Talk,_ store: MemoryStore,_ calendar: Calendar) {
    let clock = t.clock, start = clock.now, base = calendar.time
    t.loop.memory = store
    t.loop.board.date = { MainActor.assumeIsolated { base + (clock.now - start) / .seconds(1) } }
}

// Five minutes of one turn: the model looks at the screen again and again, each time before Tandem would ask it once more.
@MainActor private func workFiveMinutes(_ t: Talk) async throws {
    let retries = t.log.count("silence_retry"), answers = t.answers.count
    for n in 1...20 { try await t.look("work\(n)"); t.clock.advance(.seconds(15)) }
    #expect(t.log.count("silence_retry") == retries && t.answers.count == answers)
}

@MainActor private func recall(_ b: PolicyBench,_ query: String) async throws -> [Object] {
    let id = "recall-" + query, line = b.t.line
    b.t.created(id)
    line.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":"recall","call_id":id,
        "arguments":#"{"query":"\#(query)","history":true}"#]])
    line.emit(["type":"response.completed","response":["id":id]])
    try await b.t.until("recall") { b.replied(id) != nil }
    try await b.t.drain()
    return try #require(b.replied(id)?["tasks"] as? [Object])
}

@MainActor @Test(arguments:["stop","quit","crash"],["still running","finished meanwhile","limit passed"])
func oneOfTwoWatchesIsResumedAsItWas(end: String,build: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-two-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let calendar = Calendar(), limit = calendar.time + 3600
    let opening = "Watch the sample build in the terminal window, look at every test group as it ends, note the ones that fail, and when all of them have passed send the full result to "
    let goal = opening + "Claude Code", condition = "The terminal shows that all test groups have passed"
    let progress = String(repeating:"Group read and passed. ",count:30) + "Two groups are left."
    try #require(opening.count > 120 && progress.count > 500)

    // The first session.
    let t = Talk()
    let first = try memory(folder,t.clock,calendar)
    t.loop.memory = first
    try await t.start()
    _ = try await t.typed(opening + "Codex")
    try await t.tasks(["op":"wait","id":"t1","condition":condition,"check_seconds":60,"deadline_seconds":3600])
    try await t.answer("Watching the build.")
    _ = try await t.typed("Watch for the Juniper report")
    try await t.tasks(["op":"wait","id":"t2","condition":"The Juniper report is in the list","deadline_seconds":5400])
    try await t.answer("Watching for the report.")
    t.clock.advance(.seconds(600))
    try await t.loop.submit("Send the build result to Claude Code, not Codex")
    try await t.tasks(["op":"revise","id":"t1","goal":goal,"send_to":"Claude Code"])
    try await t.tasks(["op":"wait","id":"t1","condition":condition,"check_seconds":60,"deadline_seconds":3000])
    try await t.answer("It goes to Claude Code.")
    t.clock.advance(.seconds(300))
    try await t.tasks(["op":"progress","id":"t1","note":progress])
    // The disk has it before anything ends the session.
    let disk = try MemoryStore(directory:folder,enabled:true,now:{ limit })
    #expect(disk.tasks.first { $0.goal == goal }?.progress == progress)
    if end != "crash" { t.loop.stop(control:end == "quit" ? .quit : .button) }

    // The app starts again.
    let b = PolicyBench()
    calendar.time += build == "limit passed" ? 7200 : 1200
    let store = try memory(folder,b.t.clock,calendar)
    store.closeAbandoned()
    remember(b.t,store,calendar)
    try await b.start("Continue watching the build")
    await b.t.loop.pump(changed:true,now:b.t.clock.now)
    #expect(b.t.loop.openTasks == 0 && b.posts == 0 && b.t.log.count("watch_wake") == 0)
    let rows = try await recall(b,"build"), row = try #require(rows.first)
    #expect(rows.count == 1 && row["goal"] as? String == goal && row["send_to"] as? String == "Claude Code")
    #expect(row["condition"] as? String == condition && row["latest_progress"] as? String == progress)
    #expect(row["deadline"] as? String == ISO8601DateFormatter().string(from:limit))
    #expect(row["deadline_passed"] as? Bool == (build == "limit passed"))
    #expect(try !String(decoding:JSONSerialization.data(withJSONObject:rows),as:UTF8.self).contains("Codex"))
    if build == "limit passed" {
        #expect(row["deadline_in_seconds"] as? Int == 0)
        let report = "The time limit for that watch has passed. Tell me if I should go on."
        try await b.reply(report)
        #expect(b.t.answers.last == report)
        // Nothing is scheduled, and a change of the screen starts nothing.
        b.t.clock.advance(.seconds(600))
        await b.t.loop.pump(changed:true,now:b.t.clock.now)
        #expect(b.t.loop.board.items.isEmpty && b.t.loop.board.nextWake(now:b.t.clock.now) == nil)
        #expect(b.cards == 0 && b.posts == 0 && b.t.log.count("watch_wake") == 0)
        await b.end(); if end == "crash" { await t.finish() }
        return
    }
    #expect(abs(try #require(row["deadline_in_seconds"] as? Int) - 2400) <= 2)
    // Five minutes pass in the same turn before the watch is set. The user's one instruction is enough: the model puts the
    // task back on the list with what it read, and nothing else.
    try await workFiveMinutes(b.t)
    try await b.t.tasks(["op":"create","goal":row["goal"]!,"send_to":row["send_to"]!])
    try await b.t.tasks(["op":"progress","id":"t1","note":row["latest_progress"]!])
    b.world.place = PolicyWorld.claude
    b.world.body = "All groups passed"
    if build == "still running" {
        try await b.t.tasks(["op":"wait","id":"t1","condition":row["condition"]!,"check_seconds":60,"deadline":row["deadline"]!])
        try await b.reply("Still running. I am watching it.")
        let watch = try #require(b.t.loop.board.open.first?.watch)
        let saved = try #require(store.tasks.last?.deadline)
        #expect(b.t.loop.openTasks == 1 && watch.condition == condition && saved == limit)
        #expect(abs((try #require(watch.deadline) - b.t.clock.now) / .seconds(1) - limit.timeIntervalSince(b.t.loop.board.date())) < 1)
        await b.pass(6000)
        await b.t.loop.pump(changed:true,now:b.t.clock.now)
        #expect(b.t.log.count("watch_wake") == 1 && b.t.log.rows.last { $0["type"] as? String == "watch_wake" }?["tasks"] as? [String] == ["t1"])
    }
    #expect(try await b.send(key:true))
    await b.pass(1000)
    #expect(b.cards == 1 && b.world.posts == [["Claude","Claude","All groups passed"]],"\(b.world.posts) \(b.why())")
    try await b.t.tasks(["op":"done","id":"t1","result":"All groups passed. Sent to Claude Code."])
    try await b.reply("Sent.")
    await b.pass(6000)
    await b.t.loop.pump(changed:true,now:b.t.clock.now)
    #expect(b.t.loop.openTasks == 0 && b.cards == 1 && b.posts == 1)
    // The other watch is still only a memory.
    let other = try #require(store.tasks.first { $0.goal == "Watch for the Juniper report" })
    #expect(other.interrupted && other.condition == "The Juniper report is in the list" && other.deadline == limit + 1800)
    await b.end(); if end == "crash" { await t.finish() }
}

// Recall at 3:50, wait at 3:55, limit 4:00: the watch ends at 4:00. The model hands back the time that recall gave. A limit
// that passes in between starts no watch: the model reports it, and only the user's next instruction replaces or removes a
// limit. The other watch stays a memory.
@MainActor @Test(arguments:["watch","corrected goal","passed since recall","removed later"],["stop","crash"])
func aRecalledWatchEndsAtItsOriginalMoment(route: String,end: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-recalled-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let calendar = Calendar(), limit = calendar.time + 3600, stamp = ISO8601DateFormatter(), t = Talk()
    remember(t,try memory(folder,t.clock,calendar),calendar)
    try await t.start()
    for (n,goal) in ["Watch the sample build","Watch the photo export"].enumerated() {
        _ = try await t.typed(goal)
        try await t.tasks(["op":"wait","id":"t\(n + 1)","condition":"It ended \(n)","deadline_seconds":3600 + 600 * n])
        try await t.answer("Watching.")
    }
    if route == "corrected goal" {
        try await t.loop.submit("Tell Claude Code how it ends")
        try await t.tasks(["op":"revise","id":"t1","goal":"Watch the sample build and tell Claude Code"])
    }
    if end == "stop" { t.loop.stop(control:.button) }

    // Ten minutes before the limit, or four.
    calendar.time += route == "passed since recall" ? 3360 : 3000
    let next = Talk(), store = try memory(folder,next.clock,calendar)
    store.closeAbandoned()
    remember(next,store,calendar)
    try await next.start()
    try await next.loop.submit("Continue watching the build")
    let found = next.brain.memory?("recall",#"{"query":"build","history":true}"#)["tasks"] as? [Object]
    let row = try #require(found?.first), key = route == "corrected goal" ? "earlier_" : ""
    #expect(found?.count == 1 && row[key + "deadline"] as? String == stamp.string(from:limit) && row[key + "deadline_passed"] as? Bool == false,"\(row)")
    try await workFiveMinutes(next)
    try await next.create(row["goal"] as? String ?? "")
    var call: Object = ["op":"wait","id":"t1","condition":row[key + "condition"]!,"deadline":row[key + "deadline"]!]
    let reply = try await next.tool(call)
    if route == "passed since recall" {
        #expect(reply["status"] as? String == "failed" && (reply["reason"] as? String)?.contains("has passed, so no watch started") == true,"\(reply)")
        let report = "The time limit for the build has passed, so I am not watching it."
        try await next.answer(report)
        #expect(next.answers.last == report)
        // Nothing is scheduled, and a change of the screen starts nothing.
        next.clock.advance(.seconds(600))
        await next.loop.pump(changed:true,now:next.clock.now)
        #expect(next.loop.board.items[0].watch == nil && next.loop.board.nextWake(now:next.clock.now) == nil)
        #expect(next.brain.idle && next.log.count("watch_wake") == 0)
        // The user gives a new limit, and later none.
        call["deadline"] = nil
        for (words,value) in [("Watch it for another ten minutes",600 as Any),("Watch it without a time limit",NSNull())] {
            try await next.loop.submit(words)
            call["deadline_seconds"] = value
            let watch = try #require(try await next.tasks(call)["watch"] as? Object)
            #expect(watch["deadline_in_seconds"] as? Int == value as? Int && next.loop.board.items[0].state == .waiting,"\(watch)")
            try await next.answer("Watching the build.")
        }
    } else {
        #expect(((reply["task"] as? Object)?["watch"] as? Object)?["deadline_in_seconds"] as? Int == 300,"\(reply)")
        #expect(store.tasks.last?.deadline == limit && store.tasks.last?.watchBeforeChange == nil)
        try await next.answer("Watching the build.")
        if route == "removed later" {
            try await next.loop.submit("Drop the time limit")
            call["deadline"] = nil; call["deadline_seconds"] = NSNull()
            #expect(try await next.tool(call)["time_limit"] as? String == "The time limit set earlier was removed.")
            #expect(store.tasks.last?.deadline == nil)
            try await next.answer("Watching without a limit.")
        }
        next.clock.advance(.seconds(299))
        await next.loop.pump(changed:false,now:next.clock.now)
        #expect(next.loop.board.items[0].state == .waiting)
        next.clock.advance(.seconds(1))
        await next.loop.pump(changed:false,now:next.clock.now)
        #expect(next.loop.board.items[0].state == (route == "removed later" ? .waiting : .needsUser))
        #expect(next.log.count("watch_expired") == (route == "removed later" ? 0 : 1))
    }
    // The other one was never started again.
    let other = try #require(store.tasks.first { $0.goal == "Watch the photo export" })
    #expect(next.loop.board.items.count == 1 && other.interrupted && other.deadline == limit + 600)
    await next.finish(); if end == "crash" { await t.finish() }
}

// A watch that ran out in its own session keeps what it waited for and its limit.
@MainActor @Test func aWatchThatRanOutKeepsItsLimitInMemory() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-out-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let t = Talk(), calendar = Calendar(), store = try memory(folder,t.clock,calendar)
    t.loop.memory = store
    try await t.start()
    _ = try await t.typed("Watch the sample build")
    try await t.tasks(["op":"wait","id":"t1","condition":"READY","deadline_seconds":60])
    try await t.answer("Watching.")
    t.clock.advance(.seconds(61))
    await t.loop.pump(changed:false,now:t.clock.now)
    #expect(t.loop.board.open.first?.state == .needsUser)
    t.loop.stop(control:.button)
    #expect(store.tasks.first?.condition == "READY" && store.tasks.first?.deadline == calendar.time + 60)
    await t.finish()
}

@MainActor @Test func theTaskPromptHasTheTwoLinesOnce() {
    for line in ["Keep each task's goal and progress short and up to date, including corrections, timing and where results should go.",
                 "When resuming a task, check its current state first, then continue with what is left. Ask the user if something essential is unclear."] {
        #expect(Prompt.tasks.components(separatedBy:line).count == 2)
    }
}

// Spec 8.1 and 8.3. The preference comes along, the watches stay off, and forgetting the preference leaves the rest.
@MainActor @Test func aNewSessionKnowsThePreferenceAndStartsNothing() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-usd-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let first = Talk(memory:try MemoryStore(directory:folder,enabled:true))
    try await first.start()
    try await first.loop.submit("Remember this: Show prices in USD")
    let note = try #require(first.brain.memory?("remember",#"{"text":"Show prices in USD","asked":true}"#)["id"] as? String)
    try await first.answer("Saved.")
    for (n,goal) in ["Watch the hotel prices in USD","Watch the sample build"].enumerated() {
        _ = try await first.typed(goal)
        try await first.tasks(["op":"wait","id":"t\(n + 1)","condition":"Something new \(n)"])
        try await first.answer("Watching.")
    }
    first.loop.stop(control:.button)

    let store = try MemoryStore(directory:folder,enabled:true)
    let t = Talk(memory:store)
    let backend = try #require((t.loop.configuration["delegation"] as? Object)?["responses"] as? Object)
    let text = try #require(backend["instructions"] as? String)
    #expect(text.contains("Show prices in USD") && !text.contains("hotel") && !text.contains("sample build"))
    try await t.start()
    try await t.loop.submit("What were you watching?")
    let tool = try #require(t.brain.memory)
    func goals(_ query: String = "") -> Set<String> {
        let rows = tool("recall",#"{"query":"\#(query)","history":true}"#)["tasks"] as? [Object] ?? []
        return Set(rows.filter { $0["condition"] != nil }.compactMap { $0["goal"] as? String })
    }
    #expect(goals() == ["Watch the hotel prices in USD","Watch the sample build"])
    try await t.answer("The hotel prices and the sample build. Both are off.")
    t.clock.advance(.seconds(120))
    await t.loop.pump(changed:true,now:t.clock.now)
    #expect(t.loop.openTasks == 0 && t.log.count("watch_wake") == 0 && t.line.executed.isEmpty)

    let forgotten = tool("forget",#"{"id":"\#(note)"}"#)
    #expect(forgotten["status"] as? String == "forgotten" && forgotten["scope"] as? String == "one_entry")
    let hotel = try #require(store.tasks.first { $0.goal == "Watch the hotel prices in USD" })
    #expect((forgotten["shared_word_ids"] as? [String])?.contains(hotel.id) == true)      // It may still mention the preference.
    await t.finish()

    let next = try MemoryStore(directory:folder,enabled:true), tools = MemoryTools(store:next,session:"third")
    #expect(next.notes.isEmpty && next.tasks.filter { $0.condition != nil }.count == 2)
    try next.setEnabled(false)
    #expect(tools.handle("recall",arguments:#"{"query":"","history":true}"#)["status"] as? String == "failed")
    #expect(tools.handle("remember",arguments:#"{"text":"Other"}"#)["status"] as? String == "failed" && next.begin("Off",session:"s") == nil)
    try next.setEnabled(true)
    let rows = tools.handle("recall",arguments:#"{"query":"hotel prices","history":true}"#)["tasks"] as? [Object] ?? []
    #expect(rows.contains { $0["id"] as? String == hotel.id && $0["condition"] as? String == "Something new 0" } && next.notes.isEmpty)
}

// The same request in a new session is a new request: one card and one send, whatever memory says about the last one.
@MainActor @Test func theSameRequestInANewSessionSendsOnceMore() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-again-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    for session in 1...2 {
        let b = PolicyBench(), store = try MemoryStore(directory:folder,enabled:true)
        b.t.loop.memory = store
        try await b.start("Send Robin the lunch note")
        let past = try await recall(b,"Robin")
        #expect(past.count == session - 1)
        let carded = try await b.send(key:true,during:{
            await b.pass(4900)
            #expect(b.cards == 1 && b.posts == 0)
            await b.pass(200)
        })
        #expect(carded && b.cards == 1 && b.posts == 1,"\(b.why())")
        try await b.reply("Sent.")
        await b.end()
    }
}

// "Watch the build until three, send the line to Codex. ... Correction: to Claude Code." The watch before the correction
// wakes nothing. The new one still ends at three, unless the user's turn gives another limit or null for none. Once three
// has passed, no watch starts on it. A stop or a crash before or after the new wait leaves the same moment in memory.
@MainActor @Test(arguments:["before the new wait","corrected twice","same condition","new condition only","new number","null",
                            "passed","passed, new number","passed, null"],["stop","crash"])
func aCorrectionKeepsTheOriginalLimit(route: String,end: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-corrected-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let t = Talk(), calendar = Calendar(), begin = calendar.time, store = try memory(folder,t.clock,calendar), passed = route.hasPrefix("passed")
    t.loop.memory = store
    try await t.start()
    _ = try await t.typed("Watch the build and send the line to Codex")
    try await t.tasks(["op":"wait","id":"t1","condition":"The build ended","deadline_seconds":3600])
    try await t.answer("Watching.")
    _ = try await t.typed("Watch for the Juniper report")
    try await t.tasks(["op":"wait","id":"t2","condition":"The report is there","kind":"timed","check_seconds":9000,"deadline_seconds":7200])
    try await t.answer("Watching both.")
    let other = t.loop.board.items[1]
    t.clock.advance(.seconds(passed ? 3601 : 600))
    if passed { await t.loop.pump(changed:false,now:t.clock.now); try #require(t.loop.board.items[0].state == .needsUser) }
    try await t.loop.submit("Correction: the line goes to Claude Code")
    var left = passed ? 0 : 3000
    if route != "new condition only" {
        for goal in ["Watch the build and send the line to Claude Code"] + (route == "corrected twice" ? ["Watch the build and send the last line to Claude Code"] : []) {
            let task = try await t.tasks(["op":"revise","id":"t1","goal":goal]), earlier = task["earlier_watch"] as? Object
            #expect(earlier?["condition"] as? String == "The build ended" && earlier?["deadline_in_seconds"] as? Int == left,"\(task)")
            #expect(task["watch"] == nil && task["state"] as? String == "active","\(task)")
        }
        #expect(t.loop.board.seed(limitCharacters:4000).contains("Watched for before the task was changed: The build ended (time limit: \(left) seconds left)"))
    }
    var limit: Date? = begin + 3600, waits = false
    if route != "before the new wait" {
        // The new wait comes later than the correction. It is the same moment, with fewer seconds left.
        t.clock.advance(.seconds(300)); left = max(0,left - 300)
        var call: Object = ["op":"wait","id":"t1","condition":route == "new condition only" ? "The build passed" : "The build ended"]
        if !["new number","null"].contains(route) {
            let reply = try await t.tool(call), watch = (reply["task"] as? Object)?["watch"] as? Object
            if passed {
                #expect(reply["status"] as? String == "failed" && (reply["reason"] as? String)?.contains("has passed, so no watch started") == true,"\(reply)")
                #expect((reply["reason"] as? String)?.contains("null removes it") == true && t.loop.board.items[0].watch == nil)
            } else {
                #expect(watch?["deadline_in_seconds"] as? Int == left,"\(reply)")
                #expect((reply["time_limit"] as? String)?.contains("still holds, with \(left) seconds left") == true && (reply["time_limit"] as? String)?.contains("null removes it") == true)
                waits = true
            }
        }
        if route.hasSuffix("new number") || route.hasSuffix("null") {
            call["deadline_seconds"] = route.hasSuffix("null") ? NSNull() : 500 as Any
            let reply = try await t.tool(call), watch = (reply["task"] as? Object)?["watch"] as? Object
            #expect(reply["status"] as? String == "ok" && watch != nil,"\(reply)")
            #expect(reply["time_limit"] as? String == (route.hasSuffix("null") ? "The time limit set earlier was removed." : nil),"\(reply)")
            #expect(watch?["deadline_in_seconds"] as? Int == (route.hasSuffix("null") ? nil : 500),"\(reply)")
            limit = route.hasSuffix("null") ? nil : begin + Double(passed ? 3601 : 600) + 800
            left = 500; waits = true
        }
    }
    try await t.answer("It goes to Claude Code.")
    #expect(t.loop.board.items[1] == other)
    if !waits { await t.loop.pump(changed:true,now:t.clock.now); #expect(t.log.count("watch_wake") == 0) }
    if end == "stop" { t.loop.stop(control:.button) }

    // The next session reads it. Nothing starts.
    let next = try MemoryStore(directory:folder,enabled:true,now:{ begin + 4500 })
    next.closeAbandoned()
    let rows = MemoryTools(store:next,session:"next").handle("recall",arguments:#"{"query":"build","history":true}"#)["tasks"] as? [Object]
    let row = try #require(rows?.first), date = limit.map { ISO8601DateFormatter().string(from:$0) }
    #expect(row[waits ? "deadline" : "earlier_deadline"] as? String == date && row[waits ? "earlier_deadline" : "deadline"] == nil,"\(row)")
    #expect(row[waits ? "condition" : "earlier_condition"] as? String == (route == "new condition only" ? "The build passed" : "The build ended"))
    if limit != nil { #expect(row[waits ? "deadline_passed" : "earlier_deadline_passed"] as? Bool == true) }
    if route != "new condition only" { #expect((row["goal"] as? String)?.contains("Claude Code") == true) }
    #expect(next.tasks.first { $0.goal == "Watch for the Juniper report" }?.deadline == begin + 7200)
    await t.finish()
}

// The model answers the correction without a wait. A check for the other watch sets it later, in a turn the app started.
@MainActor @Test func aCheckThatSetsTheWatchAgainKeepsTheLimit() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-check-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let t = Talk(), calendar = Calendar(), limit = calendar.time + 3600
    t.loop.memory = try memory(folder,t.clock,calendar)
    try await t.start()
    _ = try await t.typed("Watch the build and send the line to Codex")
    try await t.tasks(["op":"wait","id":"t1","condition":"The build ended","deadline_seconds":3600])
    try await t.answer("Watching.")
    _ = try await t.typed("Watch for the Juniper report")
    try await t.tasks(["op":"wait","id":"t2","condition":"The report is there"])
    try await t.answer("Watching both.")
    t.clock.advance(.seconds(600))
    try await t.loop.submit("Correction: the line goes to Claude Code")
    try await t.tasks(["op":"revise","id":"t1","goal":"Watch the build and send the line to Claude Code"])
    try await t.answer("It goes to Claude Code.")
    t.clock.advance(.seconds(300))
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.brain.hostTurn && t.loop.board.checked == ["t2"])
    let reply = try await t.tool(["op":"wait","id":"t1","condition":"The build ended","deadline_seconds":9000])
    #expect(((reply["task"] as? Object)?["watch"] as? Object)?["deadline_in_seconds"] as? Int == 2700,"\(reply)")
    #expect((reply["time_limit"] as? String)?.contains("2700 seconds left") == true)
    try await t.answer("Still running.")
    t.loop.stop(control:.button)
    let saved = try MemoryStore(directory:folder,enabled:true).tasks.first { $0.goal?.contains("Claude Code") == true }
    #expect(saved?.deadline == limit && saved?.condition == "The build ended" && saved?.watchBeforeChange == nil)
    await t.finish()
}

// The model notes "Sent to Robin" for a task whose card was stopped, or whose action has no known outcome, and the session
// ends or dies with the task open. The next session reads Tandem's record beside that note. A send that ran later clears it.
@MainActor @Test(arguments:["card stopped","outcome unknown","sent later"],["stop","crash"])
func aClaimOnAnOpenTaskKeepsTandemsRecord(route: String,end: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-claim-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let t = Talk(memory:try MemoryStore(directory:folder,enabled:true))
    try await t.start()
    var outcome = CommandResult.ok
    t.dispatch = { act,approved in
        t.loop.guardEffect(act,approved:approved)
        let result = BatchResult(Array(repeating:outcome,count:act.commands.count))
        t.loop.effectFinished(result)
        return result
    }
    try await t.loop.submit("Send Robin hello"); try await t.create("Send Robin hello")
    if route == "outcome unknown" { t.allow = true; outcome = .failed }
    try await t.risky("first")
    let claim = try await t.tasks(["op":"progress","id":"t1","note":"Sent to Robin"])
    #expect((claim["tandem_record"] as? Object)?["card"] as? String == (route == "outcome unknown" ? "approved" : "stopped"),"\(claim)")
    if route == "sent later" { t.allow = true; try await t.risky("second"); #expect(t.line.executed.count == 1) }
    if end == "stop" { t.loop.stop(control:.button) }
    let next = try MemoryStore(directory:folder,enabled:true)
    next.closeAbandoned()
    let row = try #require((MemoryTools(store:next,session:"next").handle("recall",arguments:#"{"query":"robin","history":true}"#)["tasks"] as? [Object])?.first)
    #expect(row["latest_progress"] as? String == "Sent to Robin" && row["progress"] as? String == "unfinished")
    #expect(row["tandem_record"] as? String == (route == "sent later" ? nil : route == "card stopped" ? "the card was stopped, no approved action ran afterwards."
        : "the card was approved, its action was cut off and the outcome is unknown, no approved action ran afterwards."),"\(row)")
    #expect(next.unfinished().count == 1 && row["summary"] == nil)
    await t.finish()
}

// Two sends are open and the card that was stopped named neither. A note about one of them gets the record of that card, in
// its reply and in the next session, until an approved action runs. A note from before the card and a task without a note do not.
@MainActor @Test(arguments:["claim","ran before the card","own run later","other run later","unnamed run later","note before the card","later request"],["stop","crash"])
func aNoteAfterACardThatNamedNoTaskKeepsItsRecord(route: String,end: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-unnamed-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let t = Talk(memory:try MemoryStore(directory:folder,enabled:true))
    try await t.start()
    t.dispatch = { act,approved in
        t.loop.guardEffect(act,approved:approved)
        let result = BatchResult(Array(repeating:CommandResult.ok,count:act.commands.count))
        t.loop.effectFinished(result)
        return result
    }
    func note(_ id: String,_ text: String) async throws -> Object { try await t.tasks(["op":"progress","id":id,"note":text]) }
    _ = try await t.typed("Send Robin the letter")
    if route != "later request" { _ = try await t.typed("Send Sam the letter") }
    if route == "ran before the card" {
        try await t.loop.submit("Go on with Sam"); _ = try await note("t2","Writing to Sam")
        t.allow = true; try await t.risky("early"); t.allow = false
        try await t.answer()
    }
    if route == "note before the card" { try await t.loop.submit("Prepare it"); _ = try await note("t2","The letter to Sam is written"); try await t.answer() }
    try await t.loop.submit("Send it now")
    try await t.risky("card")
    if route == "later request" { try await t.answer("Not sent."); _ = try await t.typed("Send Sam the letter") }
    let told = ["claim","ran before the card"].contains(route)
    if route != "note before the card" {
        let card = try await note("t2","Sent to Sam")["tandem_record"] as? Object
        #expect(card?["card"] as? String == (route == "later request" ? nil : "stopped"),"\(card ?? [:])")
    }
    if route.hasSuffix("run later") {
        try await t.answer("Sent.")
        try await t.loop.submit("Again")
        if route == "own run later" { _ = try await note("t2","Sent to Sam") }
        if route == "other run later" { _ = try await note("t1","Writing to Robin") }
        let before = t.line.executed.count
        t.allow = true; try await t.risky("later"); #expect(t.line.executed.count == before + 1)
        #expect(["t1","t2"].allSatisfy { t.loop.board.unconfirmed($0) == nil })
    }
    if end == "stop" { t.loop.stop(control:.button) }
    let next = try MemoryStore(directory:folder,enabled:true)
    next.closeAbandoned()
    let rows = try #require(MemoryTools(store:next,session:"next").handle("recall",arguments:#"{"query":"letter","history":true}"#)["tasks"] as? [Object])
    let robin = try #require(rows.first { $0["goal"] as? String == "Send Robin the letter" }), sam = try #require(rows.first { $0["goal"] as? String == "Send Sam the letter" })
    #expect(sam["latest_progress"] as? String == (route == "note before the card" ? "The letter to Sam is written" : "Sent to Sam"))
    let first = route == "ran before the card" ? "an approved action ran, then " : ""
    #expect(sam["tandem_record"] as? String == (told ? "\(first)a card that named no task was stopped, no approved action ran afterwards." : nil),"\(sam)")
    // Nothing was said about Robin since that card.
    #expect(robin["tandem_record"] == nil,"\(robin)")
    if end == "crash" { await t.finish() }
}

// t1 watches the build, t2 sends a letter, and a card that named neither is stopped. A note about the build changes nothing
// about how t1 ends: with or without it, the reply to done and the entry in memory are the same.
@MainActor @Test(arguments:["run for t2","run that named no task","no run"])
func aNoteDoesNotChangeHowTheTaskEnds(route: String) async throws {
    var ends = [String]()
    for noted in [false,true] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-ends-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:folder) }
        let t = Talk(memory:try MemoryStore(directory:folder,enabled:true))
        try await t.start()
        t.dispatch = { act,approved in
            t.loop.guardEffect(act,approved:approved)
            let result = BatchResult(Array(repeating:CommandResult.ok,count:act.commands.count))
            t.loop.effectFinished(result)
            return result
        }
        _ = try await t.typed("Watch the build"); _ = try await t.typed("Send the letter")
        try await t.loop.submit("Go on")
        try await t.risky("card")
        if noted {
            let reply = try await t.tasks(["op":"progress","id":"t1","note":"Three groups passed"])
            #expect((reply["tandem_record"] as? Object)?["card"] as? String == "stopped","\(reply)")
        }
        try await t.answer("The card was stopped.")
        if route != "no run" {
            try await t.loop.submit("Send it now")
            if route == "run for t2" { try await t.tasks(["op":"progress","id":"t2","note":"Sending"]) }
            t.allow = true; try await t.risky("later"); #expect(t.line.executed.count == 1)
        }
        let done = try await t.tasks(["op":"done","id":"t1","result":"The build passed"])["tandem_record"] as? Object
        let saved = try #require(try MemoryStore(directory:folder,enabled:true).tasks.first { $0.goal == "Watch the build" })
        #expect((saved.unverified == true) == (route == "no run") && (done == nil) == (route != "no run"),"\(saved)")
        ends.append("\(done?["card"] ?? "-") \(done?["approved_actions_after"] ?? "-") \(saved.unverified ?? false) \(saved.record ?? "-") \(saved.reason?.rawValue ?? "-") \(saved.summary ?? "-")")
        t.loop.stop(control:.button)
    }
    #expect(ends[0] == ends[1],"\(ends)")
}

// Check the actual delegated prompt and user messages. The model chooses when to recall.
@MainActor @Test(arguments:[false,true], [
    "Continue watching the build.", "Pick up the build watch where we left off.",
    "Leave the old watches paused.", "What is on screen?"
])
func earlierTaskInstructionsFollowMemory(enabled: Bool, words: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let t = Talk(memory:try MemoryStore(directory:folder,enabled:enabled))
    let config = t.loop.configuration
    let backend = try #require((config["delegation"] as? Object)?["responses"] as? Object)
    let tools = try #require(backend["tools"] as? [Object])
    #expect(tools.contains { $0["name"] as? String == "recall" } == enabled)
    let prompt = try #require(backend["instructions"] as? String)
    let lookup = "When the user refers to work from an earlier session, first recall its saved task with history true, then check the current screen."
    let scope = "Resume only the task the user requested. If its original deadline has passed, report that and leave the task paused. If it is finished, report the result once and carry out only any remaining requested follow-up. Otherwise preserve its original deadline, progress and destination. If several tasks match and the choice matters, ask which one."
    for rule in [lookup,scope] {
        #expect(prompt.components(separatedBy:rule).count == (enabled ? 2 : 1))
        #expect((config["instructions"] as? String)?.contains(rule) == false)
    }
    try await t.start()
    let next = "Show me the time."
    for request in [words,next] {
        let count = t.line.messages.count
        try await t.loop.submit(request)
        #expect(Array(t.line.messages.dropFirst(count)) == [request])
        #expect(t.loop.board.open.isEmpty && t.line.executed.isEmpty)
        try await t.answer()
    }
    await t.finish()
}
