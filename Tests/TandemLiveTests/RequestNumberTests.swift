import ApplicationServices
import ClockSupport
import CoreGraphics
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemMemory
@testable import TandemSession

// Which user request does a task come from? These tests run the product's loop, brain, task
// list, reconnect loop and callbacks over a scripted service. Nothing reaches the desktop.

@MainActor private final class Line: Brain, SessionLog, EventPoster {
    let (events, stream) = AsyncStream<Data>.makeStream()
    var sent = [Object](), rows = [Object](), frames = 0
    var executed = [Act]()
    func connect(key: String) async throws {}
    func send(_ event: Object) throws { sent.append(event) }
    func close() { stream.finish() }
    func write(_ direction: String, _ event: Object) { rows.append(event) }
    // The product's own pattern, from EventLog.safe.
    func safe(_ text: String) -> String {
        text.replacingOccurrences(of:#"sk-[\w*-]{8,}"#,with:"[redacted]",options:.regularExpression)
    }
    func post(_ event: OSEvent) throws { Issue.record("Unexpected desktop input") }
    func emit(_ event: Object) { stream.yield(try! JSONSerialization.data(withJSONObject:event)) }
    func count(_ type: String) -> Int { rows.filter { $0["type"] as? String == type }.count }
    var creates: Int { sent.filter { $0["type"] as? String == "response.create" }.count }
    // What went out as the user's own message, apart from screenshots.
    var messages: [String] {
        sent.compactMap { ($0["item"] as? Object)?["content"] as? [Object] }.flatMap { $0 }.compactMap { $0["text"] as? String }
            .filter { !$0.hasPrefix("{") }
    }
}

@MainActor private final class Talk {
    let clock = ManualClock(), log = Line(), loop: Loop
    private(set) var lines = [Line](), brains = [LiveBrain](), seeds = [[String]](), answers = [String]()
    var dispatch: ((Act,Bool) async -> BatchResult)?
    var decide: ((String) async -> ToolBridge.Review)?
    var allow = false
    var settle: () async throws -> Bool = { true }
    private let executor: TandemInput.Executor
    private var session: Task<String, Error>?
    private var responses = 0, marks = 0
    var line: Line { lines.last! }
    var brain: LiveBrain { brains.last! }

    init(memory: MemoryStore? = nil, poster: (any EventPoster)? = nil) {
        executor = TandemInput.Executor(testSink:poster ?? log)
        loop = Loop(executor:executor,log:log)
        loop.clock = clock
        loop.tasksEnabled = true
        loop.memory = memory
        loop.onAnswer = { [unowned self] in answers.append($0) }
    }
    // Each connection is wired as Loop.attempt wires it.
    func start() async throws {
        session = Task { [unowned self] in
            try await loop.sustain(renew:true) { [unowned self] seed in
                let line = Line()
                let live = LiveBrain(transport:line,log:line,settle:{ [unowned self] in try await settle() },capture:{
                    line.frames += 1
                    return (Frame(id:"f_\(line.frames)",bounds:CGRect(x:0,y:0,width:100,height:100),width:100,height:100),Data([0]),line.frames)
                },execute:{ [unowned self] act,approved in
                    line.executed.append(act)
                    if let dispatch { return await dispatch(act,approved) }
                    return BatchResult([.ok])
                },review:{ [unowned self] pending in await decide?(pending) ?? (allow ? .approved : .declined) })
                live.clock = clock
                loop.attachTasks(live)
                loop.attachRequests(live)
                live.seed = seed ?? []
                seeds.append(seed ?? [])
                lines.append(line)
                brains.append(live)
                defer { live.close() }
                if seed != nil { loop.restore(live) }
                return try await live.run { [unowned self] in
                    loop.enableTakeover(live,bridge:ToolBridge(executor:executor))
                    if seed != nil { loop.reconnected() }
                }
            }
        }
        try await opened(1)
    }
    private func opened(_ count: Int) async throws {
        try await until("connection \(count)") { lines.count == count }
        line.emit(["type":"session.started"])
        try await until("first frame") { line.frames == 1 && brain.idle }
    }
    func drop() async throws {
        let count = lines.count
        line.close()
        try await until("gap") { log.count("connection_ended") == count }
        clock.advance(.seconds(count))      // The waits are 1 and then 2 seconds.
        try await opened(count + 1)
    }
    func finish() async { loop.stop(); line.close(); _ = try? await session?.value }

    func until(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<20_000 { if done() { return }; await Task.yield() }
        throw Failure("Never happened: " + what)
    }
    // The reader logs an unknown event by name. Then the consumer catches up.
    func drain() async throws {
        marks += 1
        let mark = "test.mark\(marks)", line = line
        line.emit(["type":mark])
        try await until(mark) { line.count(mark) == 1 }
        for _ in 0..<200 { await Task.yield() }
    }
    func say(_ parts: String...) async throws {
        for part in parts { line.emit(["type":"session.input_transcript.delta","delta":part]) }
        try await drain()
    }
    func voice(_ text: String) async throws {
        line.emit(["type":"session.output_transcript.delta","delta":text])
        try await drain()
    }
    func delegate(_ id: String) { line.emit(["type":"session.delegation.created","delegation":["response_id":id]]) }
    func created(_ id: String) { line.emit(["type":"response.created","response":["id":id]]) }
    // One response holding one tasks call. Returns the task it changed.
    @discardableResult func tasks(_ arguments: Object, in response: String? = nil) async throws -> Object {
        responses += 1
        let id = response ?? "r\(responses)", call = "c\(responses)", line = line
        created(id)
        let json = String(decoding:try JSONSerialization.data(withJSONObject:arguments),as:UTF8.self)
        line.emit(["type":"response.output_item.done","response_id":id,
                   "item":["type":"function_call","name":"tasks","arguments":json,"call_id":call]])
        line.emit(["type":"response.completed","response":["id":id]])
        func output() -> Object? { line.sent.compactMap { $0["item"] as? Object }.last { $0["call_id"] as? String == call } }
        try await until("result of " + call) { output() != nil }
        try await drain()
        let text = try #require((output()?["output"] as? [Object])?.first?["text"] as? String)
        let result = try #require(JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object)
        #expect(result["status"] as? String == "ok")
        return result["task"] as? Object ?? [:]
    }
    @discardableResult func create(_ goal: String, in response: String? = nil) async throws -> Int? {
        try await tasks(["op":"create","goal":goal],in:response)["request"] as? Int
    }
    func answer(_ text: String = "Done") async throws {
        responses += 1
        let count = answers.count
        created("r\(responses)")
        line.emit(["type":"response.output_text.done","response_id":"r\(responses)","text":text])
        line.emit(["type":"response.completed","response":["id":"r\(responses)"]])
        try await until("answer") { answers.count == count + 1 }
        try await drain()
    }
    // A whole typed request that becomes one task. Returns the number the task reports.
    func typed(_ goal: String) async throws -> Int? {
        try await loop.submit(goal)
        let number = try await create(goal)
        try await answer()
        return number
    }
    func spoken(_ goal: String) async throws -> Int? {
        let cut = goal.index(goal.startIndex,offsetBy:goal.count / 2)
        try await say(String(goal[..<cut]),String(goal[cut...]))
        responses += 1
        let id = "d\(responses)"
        delegate(id)
        let number = try await create(goal,in:id)
        try await answer()
        return number
    }
    var numbers: [Int] { loop.board.items.map(\.request) }
}

// A split spoken request overtakes the previous search. Late calls can consume
// the pending responses without ever doing the new work.
@MainActor @Test(arguments:["answer","reminder","interruption","correction","stop","silent"])
func discardedSpeechRepliesRecoverDesktopWork(path: String) async throws {
    let t = Talk()
    var reports = [String]()
    t.loop.onRecovery = { reports.append($0) }
    try await t.start()
    let l = t.line
    func advance(_ seconds: Int) async throws {
        t.clock.advance(.seconds(seconds))
        try await t.drain()
    }
    func end(_ id: String, _ text: String? = nil) async throws {
        if let text { l.emit(["type":"response.output_text.done","response_id":id,"text":text]) }
        l.emit(["type":"response.completed","response":["id":id]])
        try await t.drain()
    }
    func tool(_ id: String, frame: String? = nil, command: String? = nil) async throws {
        let action = command ?? #"{"do":"click","x":\#(l.frames % 30 + 1),"y":5}"#
        let args = frame.map { #"{"frame_id":"\#($0)","commands":[\#(action)]}"# } ?? "{}"
        l.emit(["type":"response.output_item.done","response_id":id,
                "item":["type":"function_call","name":frame == nil ? "look":"act","arguments":args,"call_id":"call_" + id]])
        try await t.drain()
        try await end(id)
    }

    try t.brain.pause(reason:"speech")
    t.brain.resume()
    try await t.say("Is it a rental")
    try await advance(2)
    try await t.say(" You can search by")
    t.created("search"); try await t.drain()
    try await t.say(" VIN, right")
    try await tool("search",frame:"f_\(l.frames)")
    // The extra words arrived after the first request. Its response no
    // longer has authority even when it names the newest screenshot.
    #expect(l.executed.isEmpty)
    try await advance(2)
    for i in 1...16 {
        t.created("search_\(i)")
        try await tool("search_\(i)",frame:"f_\(l.frames)")
    }
    t.created("vin"); try await end("vin","Personal use")
    try await t.voice("Personal use")
    t.delegate("duplicate"); t.created("duplicate"); try await end("duplicate","Yes, personal use")

    let prior = l.executed.count
    let interrupted = !["answer","reminder"].contains(path)
    // Keep the outstanding prior recheck in the race even if the duplicate
    // was already recognised and dropped.
    if interrupted, t.brain.idle { try t.brain.text("Check the earlier answer") }
    try await t.say("Okay, copy this Q5 into a")
    t.delegate("split"); t.created("split"); try await t.drain()
    if interrupted {
        // Force a real interruption here too, independently of whether the
        // preceding research was still considered active.
        try t.brain.pause(reason:"speech")
        t.brain.resume()
    }
    try await t.say(" new Codex desktop chat")
    try await end("split")
    try await t.say(" and compare it with the previous Q5")
    try await t.voice("I will set it up")
    try await advance(2)
    try await t.voice(" with the comparison request")
    t.delegate("late"); t.created("late"); try await t.drain()
    try await tool("late",frame:"f_1")
    t.created("one"); try await tool("one")
    try await advance(3)
    t.created("two"); try await tool("two")

    #expect(prior == 16)
    #expect(l.executed.count == prior)
    #expect(l.rows.contains { $0["reason"] as? String == "stale_frame" })
    if path == "stop" {
        try t.brain.stopTask()
        let sent = l.creates
        try await advance(60)
        #expect(l.creates == sent && l.executed.count == prior && !t.brain.speechPending)
        await t.finish()
        return
    }

    func wire(after sent: Int) -> String {
        l.sent.dropFirst(sent).compactMap { ($0["item"] as? Object)?["content"] as? [Object] }
            .flatMap { $0 }.compactMap { $0["text"] as? String }.joined(separator:" ")
    }
    let sent = l.sent.count, creates = l.creates, frames = l.frames
    try await advance(3)
    if interrupted {
        #expect(l.creates == creates + 1)
        #expect(l.frames > frames)
        let retry = wire(after:sent)
        #expect(retry.contains("f_\(l.frames)"))
        #expect(retry.contains("copy this Q5"))
        #expect(retry.contains("new Codex desktop chat"))
        #expect(retry.contains("compare it with the previous Q5"))
        #expect(reports.last == "Rechecking the screen…")
    } else {
        // With the previous answer complete, the second look can already
        // serve this request. It returned a frame and asked for the next step.
        #expect(l.creates == creates && l.frames == frames)
        #expect(l.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == "call_two" })
        #expect(!t.brain.speechPending)
    }
    if path == "silent" {
        try await advance(20)
        #expect(reports.last == "Still waiting for a desktop response…")
        #expect(l.creates == creates + 1 && l.executed.count == prior)
        await t.finish()
        return
    }
    if path == "reminder" || path == "correction" {
        let before = l.creates, previousFrame = l.frames, start = l.sent.count
        try await t.say("Open the desktop app")
        try await t.voice("I am opening it")
        try await advance(4)
        #expect(l.creates == before + 1)
        #expect(l.frames > previousFrame)
        #expect(wire(after:start).contains("Open the desktop app"))
        if path == "correction" {
            // The stale result and both rechecks still have unclaimed slots.
            // None of their late replies may act on the corrected request.
            for id in ["old-result","old-retry","old-repeat"] {
                t.created(id)
                try await tool(id,frame:"f_1")
                #expect(l.executed.count == prior)
            }
            let requested = l.creates
            try await advance(3)
            #expect(l.creates == requested + 1)
        }
    }

    let frame = "f_\(l.frames)"
    t.created("open")
    try await tool("open",frame:frame,command:#"{"do":"open_app","name":"Codex"}"#)
    #expect(l.executed.count == prior + 1)
    #expect(l.executed.last?.frame_id == frame)
    #expect(l.executed.last?.commands == [.openApp("Codex")])
    try await t.answer("Opened")
    #expect(!t.brain.speechPending)
    try await t.say("What is visible?")
    t.delegate("next"); t.created("next"); try await end("next","A new chat")
    #expect(t.answers.last == "A new chat")
    #expect(l.executed.count == prior + 1)
    await t.finish()
}

// The reported case.
@MainActor @Test func spokenAndTypedRequestsCountInOrder() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-numbers-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), t = Talk(memory:store)
    try await t.start()
    let goals = ["Observe OAK","Observe BIRCH","Observe PINE","Observe MAPLE"]
    var shown = [Int?]()
    shown.append(try await t.spoken(goals[0]))
    shown.append(try await t.typed(goals[1]))
    shown.append(try await t.spoken(goals[2]))
    shown.append(try await t.typed(goals[3]))
    #expect(shown == [1,2,3,4] && t.numbers == [1,2,3,4])
    #expect(t.loop.requests == goals)
    #expect(Set(store.tasks.map(\.title)) == Set(goals) && store.tasks.count == 4)
    await t.finish()
}

// However one spoken request arrives, it is one number and one entry with its final words.
@MainActor @Test(arguments:["fragments","space","trailingSpace","delegationFirst","lateDelegation","lateWords","wordsAfterTheTask",
                            "handoff","handoffThenDelegation","silenceRetry"])
func oneSpokenRequestIsOneNumber(route: String) async throws {
    let t = Talk()
    try await t.start()
    var number: Int?
    switch route {
    case "space", "trailingSpace":
        if route == "space" { try await t.say("Observe"," ","OAK.") }
        else { try await t.say("Observe OAK."," ") }
        t.delegate("a")
        number = try await t.create("Observe OAK",in:"a")
    case "delegationFirst":
        t.delegate("a")
        try await t.say("Observe"," OAK",".")
        number = try await t.create("Observe OAK",in:"a")
    case "lateDelegation":
        try await t.say("Observe"," OAK",".")
        t.clock.advance(.milliseconds(3900))
        try await t.drain()
        t.delegate("a")
        number = try await t.create("Observe OAK",in:"a")
    case "lateWords":
        try await t.say("Observe")
        t.delegate("a")
        try await t.say(" OAK",".")
        number = try await t.create("Observe OAK",in:"a")
    case "wordsAfterTheTask":
        try await t.say("Observe")
        t.delegate("a")
        number = try await t.create("Observe OAK",in:"a")
        #expect(t.loop.requests == ["Observe"])
        try await t.say(" OAK",".")
    case "handoff", "handoffThenDelegation":
        try await t.say("Observe"," OAK",".")
        try await t.voice("Sure.")
        t.clock.advance(.seconds(4))
        try await t.until("handoff") { t.line.count("voice_handoff") == 1 && t.line.creates == 1 }
        if route != "handoff" { t.delegate("a") }
        number = try await t.create("Observe OAK",in:"a")
    case "silenceRetry":
        try await t.say("Observe"," OAK",".")
        t.delegate("a")
        number = try await t.create("Observe OAK",in:"a")
        t.clock.advance(.seconds(20))
        try await t.until("retry") { t.line.count("silence_retry") == 1 && t.line.creates == 2 }
    default:
        try await t.say("Obs","erve"," O","AK",".")
        t.delegate("a")
        number = try await t.create("Observe OAK",in:"a")
    }
    #expect(number == 1 && t.loop.requests == ["Observe OAK."])
    // Another goal from the same words shares the number.
    #expect(try await t.create("Also from the same request") == 1)
    try await t.answer()
    #expect(t.line.count("voice_handoff") == (route.hasPrefix("handoff") ? 1 : 0))
    #expect(try await t.typed("Observe BIRCH") == 2)
    #expect(t.numbers == [1,1,2] && t.loop.requests == ["Observe OAK.","Observe BIRCH"])
    await t.finish()
}

// A correction by voice takes the newer number, whatever the assistant was doing when it came.
@MainActor @Test(arguments:["later","thinking","interrupting","duringTyped"])
func aSpokenRevisionTakesTheNewerNumber(moment: String) async throws {
    let t = Talk()
    try await t.start()
    if moment == "duringTyped" { try await t.loop.submit("Observe OAK") }
    else { try await t.say("Observe OAK"); t.delegate("a") }
    #expect(try await t.create("Observe OAK",in:"a") == 1)
    switch moment {
    case "later": try await t.answer()
    case "interrupting":
        // Words during a running action revoke it.
        var held = true
        t.settle = { try await t.until("release") { !held }; return true }
        t.created("b")
        t.line.emit(["type":"response.output_item.done","response_id":"b",
                     "item":["type":"function_call","name":"look","arguments":"{}","call_id":"look"]])
        try await t.drain()
        try await t.say("Make it")
        #expect(t.line.count("interrupted_call") == 1)
        held = false
        t.settle = { true }
    default: t.created("b"); try await t.drain()      // The response is open and holds no tool call.
    }
    try await t.say(moment == "interrupting" ? " PINE" : "Make it PINE")
    t.delegate("n")
    let task = try await t.tasks(["op":"revise","id":"t1","goal":"Observe PINE"],in:"n")
    #expect(task["request"] as? Int == 2 && t.numbers == [2])
    #expect(t.loop.requests == ["Observe OAK","Make it PINE"])
    await t.finish()
}

// Nothing was asked, so nothing is counted.
@MainActor @Test func wakesNoiseAndEmptyTranscriptsAddNoRequest() async throws {
    let t = Talk()
    try await t.start()
    #expect(try await t.typed("Watch for READY") == 1)
    try await t.loop.submit("Watch for READY")          // The same typed words again are still one request.
    try await t.tasks(["op":"wait","id":"t1","condition":"READY appears"])
    try await t.answer("Watching.")
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.line.count("wake") == 1 && t.brain.hostTurn)
    try await t.tasks(["op":"progress","id":"t1","note":"Not yet"])
    try await t.answer("Still waiting.")
    try await t.say(""," ",".","…","\n")
    t.line.emit(["type":"session.speech_started"])
    try await t.drain()
    #expect(t.loop.requests == ["Watch for READY"])
    #expect(try await t.typed("Observe BIRCH") == 2)
    try await t.say(".")                                // A stray mark after typed words.
    #expect(t.loop.requests == ["Watch for READY","Observe BIRCH"])
    #expect(try await t.spoken("Observe PINE") == 3)
    await t.finish()
}

// The voice answers on its own, or the assistant answers with no task. Either way it is one request.
@MainActor @Test(arguments:["voice","assistant"]) func anAnswerWithNoTaskIsCountedOnce(by: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-numbers-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), t = Talk(memory:store)
    try await t.start()
    try await t.say("Which tree"," is that?")
    if by == "voice" {
        try await t.voice("An oak.")
        t.clock.advance(.seconds(4))
        try await t.until("handoff") { t.line.creates == 1 }
    } else { t.delegate("a") }
    try await t.answer("It is an oak.")
    #expect(t.loop.requests == ["Which tree is that?"] && store.tasks.map(\.title) == ["Which tree is that?"])
    #expect(try await t.typed("Observe BIRCH") == 2)
    await t.finish()
}

@MainActor @Test func theCountPassesTwentyAndAReconnect() async throws {
    let t = Talk()
    try await t.start()
    for n in 1...24 {
        let number = n.isMultiple(of:2) ? try await t.typed("Observe \(n)") : try await t.spoken("Observe \(n)")
        #expect(number == n)
    }
    #expect(t.loop.requests == (5...24).map { "Observe \($0)" })
    try await t.drop()
    // The new connection numbers its own spoken turns from the start again. The loop's count goes on.
    #expect(try await t.spoken("Observe 25") == 25)
    try await t.say("No,"," make it")
    t.delegate("last")
    try await t.say(" 26 instead")
    #expect(t.loop.requests == (7...25).map { "Observe \($0)" } + ["No, make it 26 instead"])
    try await t.drop()
    #expect(t.seeds[2].last == "Latest request from the user: No, make it 26 instead")
    #expect(try await t.typed("Observe 27") == 27)
    await t.finish()
}

// A rebuilt connection learns what was said as history. It is never sent as a request.
@MainActor @Test func aReconnectTellsSpokenRequestsOnceAndSendsNone() async throws {
    let t = Talk()
    try await t.start()
    _ = try await t.spoken("Observe OAK")
    _ = try await t.typed("Observe BIRCH")
    try await t.say("Observe")
    t.delegate("a")
    try await t.say(" PINE")
    try await t.drop()
    let told = t.seeds[1].filter { $0.contains("request from the user: ") }
    #expect(told == ["Earlier request from the user: Observe OAK","Earlier request from the user: Observe BIRCH",
                     "Latest request from the user: Observe PINE"])
    t.clock.advance(.seconds(60))
    try await t.drain()
    #expect(t.line.creates == 0 && t.line.messages == t.seeds[1])
    await t.finish()
}

// Words spoken while a typed request still waits for its screenshot. After a drop the typed one
// goes out once as a request, and the spoken one is only told.
@MainActor @Test func speechAfterAnUnsentTypedRequestResendsNothing() async throws {
    let t = Talk()
    try await t.start()
    #expect(try await t.typed("Observe OAK") == 1)
    var held = true
    t.settle = { try await t.until("release") { !held }; return true }
    let sending = Task { try? await t.loop.submit("Observe BIRCH") }
    try await t.drain()
    try await t.say("Observe PINE")
    #expect(t.loop.requests == ["Observe OAK","Observe BIRCH","Observe PINE"])
    t.line.close()
    try await t.until("gap") { t.log.count("connection_ended") == 1 }
    held = false
    t.settle = { true }
    t.clock.advance(.seconds(1))
    try await t.until("connection 2") { t.lines.count == 2 }
    t.line.emit(["type":"session.started"])
    try await t.until("request") { t.line.creates == 1 }
    try await t.drain()
    _ = await sending.value
    let told = t.seeds[1].filter { $0.contains("request from the user: ") }
    #expect(told == ["Earlier request from the user: Observe OAK","Latest request from the user: Observe PINE"])
    #expect(t.line.messages == t.seeds[1] + ["Observe BIRCH"] && t.line.creates == 1)
    await t.finish()
}

// Spoken words pass the log's secret filter before they are kept, also when a key arrives in pieces.
@MainActor @Test func aSpokenSecretIsNotKept() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-numbers-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), t = Talk(memory:store)
    try await t.start()
    try await t.say("Is sk-test","0000","11112222"," my key?")
    #expect(t.loop.requests == ["Is [redacted] my key?"])
    t.delegate("a")
    try await t.answer("Yes.")
    #expect(!store.tasks.contains { $0.title.contains("0000") } && t.loop.requests == ["Is [redacted] my key?"])
    try await t.drop()
    #expect(!t.seeds[1].contains { $0.contains("0000") } && t.seeds[1].last?.hasSuffix("Is [redacted] my key?") == true)
    await t.finish()
}

// Each spoken turn counts, also with words used before. Typed repeats keep today's rule.
@MainActor @Test func theSameWordsSpokenAgainAreAnotherRequest() async throws {
    let t = Talk()
    try await t.start()
    #expect(try await t.typed("Observe OAK") == 1)
    #expect(try await t.typed("Observe OAK") == 1)
    #expect(try await t.spoken("Observe OAK") == 2)
    #expect(try await t.spoken("Observe OAK") == 3)
    #expect(try await t.typed("Observe OAK") == 4)
    await t.finish()
}

// With memory off, the answer used to count as new words from the user and lift a standing No.
@MainActor @Test func anAnswerDoesNotLiftANo() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Send the sample letter")
    t.created("a")
    let json = #"{"frame_id":"f_2","commands":[{"do":"key","keys":["return"]}],"needs_confirmation":true}"#
    t.line.emit(["type":"response.output_item.done","response_id":"a",
                 "item":["type":"function_call","name":"act","arguments":json,"call_id":"send"]])
    t.line.emit(["type":"response.completed","response":["id":"a"]])
    try await t.until("No") { t.line.count("decision") == 1 }
    // The answer after a declined action ends the turn. A second one used to be asked for, and
    // whatever the model writes, the app reports the declined action itself.
    let creates = t.line.creates
    try await t.answer("Done.")
    #expect(t.line.count("completion_rejected") == 0 && t.line.creates == creates)
    #expect(t.answers == [LiveBrain.declinedAnswer])
    #expect(t.loop.denialStanding && t.loop.requests == ["Send the sample letter"])
    await t.finish()
}

// Words spoken while a typed request or a watch check runs, which Live never hands over. They are
// a request of their own, and the one before keeps its words.
@MainActor @Test(arguments:["typed","wake"],["answered","dropped","steered"])
func wordsDuringOtherWorkAreTheirOwnRequest(work: String, end: String) async throws {
    let t = Talk()
    try await t.start()
    try await t.say("Observe"," OAK")
    t.delegate("a")
    #expect(try await t.create("Observe OAK",in:"a") == 1)
    try await t.tasks(["op":"wait","id":"t1","condition":"READY appears"])
    try await t.answer("Watching.")
    if work == "typed" { try await t.loop.submit("Observe BIRCH") }
    else {
        await t.loop.pump(changed:true,now:t.clock.now)
        try #require(t.brain.hostTurn)
    }
    try await t.tasks(["op":"progress","id":"t1","note":"Looking"])
    let before = t.loop.requests
    t.created("open")
    try await t.say("Then"," PINE")
    switch end {
    case "answered":
        t.line.emit(["type":"response.output_text.done","response_id":"open","text":"Seen."])
        t.line.emit(["type":"response.completed","response":["id":"open"]])
        try await t.drain()
    case "dropped": try await t.drop()
    default:
        try await t.loop.steer("Observe MAPLE")
        try await t.answer()
    }
    #expect(t.loop.requests == before + ["Then PINE"] + (end == "steered" ? ["Observe MAPLE"] : []))
    if end == "dropped" { #expect(t.seeds[1].last == "Latest request from the user: Then PINE") }
    #expect(try await t.typed("Observe ELM") == t.loop.requests.count)
    await t.finish()
}

@MainActor private extension Talk {
    // One reviewed click, in a response of its own or in one already open. Returns after Tandem decided.
    func review(_ call: String, in response: String? = nil, begun: Bool = false, arguments:String? = nil) async throws {
        let id = response ?? call, line = line
        let args = arguments ?? #"{"frame_id":"f_\#(line.frames)","needs_confirmation":true,"commands":[{"do":"click","x":50,"y":50}]}"#
        if !begun { created(id) }
        line.emit(["type":"response.output_item.done","response_id":id,
                   "item":["type":"function_call","name":"act","arguments":args,"call_id":call]])
        line.emit(["type":"response.completed","response":["id":id]])
        try await until("decision on " + call) {
            line.rows.contains { $0["type"] as? String == "decision" && $0["call_id"] as? String == call }
        }
        try await drain()
    }
    // One ordinary click that needs no review. Returns after its result went out.
    func plain(_ call: String) async throws {
        let line = line
        let args = #"{"frame_id":"f_\#(line.frames)","commands":[{"do":"click","x":20,"y":20}]}"#
        created(call)
        line.emit(["type":"response.output_item.done","response_id":call,
                   "item":["type":"function_call","name":"act","arguments":args,"call_id":call]])
        line.emit(["type":"response.completed","response":["id":call]])
        try await until("result of " + call) { line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == call } }
        try await drain()
    }
    // One look. Returns after its screenshot went out.
    func look(_ call: String) async throws {
        let line = line
        created(call)
        line.emit(["type":"response.output_item.done","response_id":call,
                   "item":["type":"function_call","name":"look","arguments":"{}","call_id":call]])
        line.emit(["type":"response.completed","response":["id":call]])
        try await until("result of " + call) { line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == call } }
        try await drain()
    }
    // One tasks call in a response of its own. Returns the whole reply, failed or not.
    func tool(_ arguments: Object) async throws -> Object {
        responses += 1
        let id = "r\(responses)", call = "c\(responses)", line = line
        created(id)
        let json = String(decoding:try JSONSerialization.data(withJSONObject:arguments),as:UTF8.self)
        line.emit(["type":"response.output_item.done","response_id":id,
                   "item":["type":"function_call","name":"tasks","arguments":json,"call_id":call]])
        line.emit(["type":"response.completed","response":["id":id]])
        func output() -> Object? { line.sent.compactMap { $0["item"] as? Object }.last { $0["call_id"] as? String == call } }
        try await until("reply to " + call) { output() != nil }
        try await drain()
        let text = try #require((output()?["output"] as? [Object])?.first?["text"] as? String)
        return try #require(JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object)
    }
    // The model claims the goal is finished. True when the board refused and the goal is still open.
    func refusesDone(_ id: String, _ claim: String = "Sent") async throws -> Bool {
        let reply = try await tool(["op":"done","id":id,"result":claim])
        guard let item = loop.board.items.first(where:{ $0.id == id }) else { return false }
        return reply["status"] as? String == "failed" && item.state.isOpen && item.result == nil
    }
    // A risky action, whatever becomes of it. Returns once its result has gone back to the model.
    func risky(_ call: String) async throws {
        let line = line
        let args = #"{"frame_id":"f_\#(line.frames)","needs_confirmation":true,"commands":[{"do":"click","x":50,"y":50}]}"#
        created(call)
        line.emit(["type":"response.output_item.done","response_id":call,
                   "item":["type":"function_call","name":"act","arguments":args,"call_id":call]])
        line.emit(["type":"response.completed","response":["id":call]])
        try await until("result of " + call) { line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == call } }
        try await drain()
    }
    var withheld: Int { line.count("review_withheld") }
    var prompts: Int { line.count("needs_confirmation") }
    var repeats: Int { line.rows.filter { $0["repeat"] as? Bool == true }.count }
    var allowed: Int { line.rows.filter { $0["type"] as? String == "decision" && $0["allowed"] as? Bool == true }.count }
    // A spoken request, its task and a first review that the user declines.
    func declineFirstDraft() async throws {
        try await say("Send the first draft")
        delegate("initial")
        try #require(try await create("Send the first draft",in:"initial") == 1)
        try await review("first")
        try #require(loop.denialStanding && brain.refusedCurrent && prompts == 1 && allowed == 0)
    }
}

// After a declined review the app shows and remembers what Tandem knows, whatever the model
// writes. The next request is answered in the model's own words again.
@MainActor @Test func aDeclinedReviewIsReportedInTandemsWords() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Send the sample")
    try await t.review("first")
    try #require(t.loop.denialStanding && t.prompts == 1)
    let creates = t.line.creates
    try await t.answer("Done. I sent it.")
    #expect(t.answers == [LiveBrain.declinedAnswer] && t.line.creates == creates)
    #expect(t.line.count("completion_rejected") == 0 && t.allowed == 0)
    #expect(t.log.rows.last { $0["type"] as? String == "answer" }?["text"] as? String == LiveBrain.declinedAnswer)
    try await t.loop.submit("What happened?")
    try await t.answer("You declined it.")
    #expect(t.answers.last == "You declined it." && t.prompts == 1)
    await t.finish()
}

// Codex's acceptance probe, 28 December: after a declined send, ordinary typing ran and the model
// then wrote that the email went through. The No holds for the whole request, so the app still
// reports the declined action, before or after other work. Work that ran keeps its completion
// check. The report names only the declined action, so it cannot deny an earlier approved one.
@MainActor @Test(arguments:["workAfter","approvedBefore"]) func otherWorkDoesNotHideADeclinedAction(order: String) async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Send both notes")
    if order == "approvedBefore" {
        t.allow = true
        try await t.review("one")
        t.allow = false
        try #require(t.allowed == 1 && !t.loop.denialStanding)
        try await t.look("check")   // An approved effect is inspected before the next one.
    }
    try await t.review("send")
    try #require(t.loop.denialStanding && t.brain.refusedCurrent)
    let prompts = t.prompts
    if order == "workAfter" {
        t.settle = { false }
        try await t.plain("typing")
        try #require(t.brain.refusedCurrent)
    }
    let creates = t.line.creates
    if order == "workAfter" {
        // The typing ran on a changing screen, so its check asks once more before the turn ends.
        t.created("claim")
        t.line.emit(["type":"response.output_text.done","response_id":"claim","text":"The email went through successfully."])
        t.line.emit(["type":"response.completed","response":["id":"claim"]])
        try await t.drain()
        #expect(t.line.count("completion_rejected") == 1 && t.answers.isEmpty && t.line.creates == creates + 1)
    }
    try await t.answer("The email went through successfully.")
    #expect(t.line.count("completion_rejected") == (order == "workAfter" ? 1 : 0))
    #expect(t.line.creates == creates + (order == "workAfter" ? 1 : 0))
    #expect(t.answers == [LiveBrain.declinedAnswer] && t.prompts == prompts)
    #expect(t.allowed == (order == "approvedBefore" ? 1 : 0))
    #expect(!LiveBrain.declinedAnswer.localizedCaseInsensitiveContains("nothing"))
    await t.finish()
}

// The old model response ends between two transcript deltas.
// Neither a send verb nor a negation can be lost at that boundary.
@MainActor @Test(arguments:["Send", "Do not", "Send Robin,"], [false, true])
func aClosingReplyCannotSplitNewSpeech(first: String, spoken: Bool) async throws {
    let t = Talk()
    try await t.start()
    let question = spoken ? "Okay" : "Was the earlier message cancelled?"
    if spoken {
        try await t.say(" " + question)
        try await t.voice("It wasn’t sent.")
        t.delegate("closing")
    } else {
        try await t.loop.submit(question)
    }
    t.created("closing")
    t.line.emit(["type":"response.output_text.done","response_id":"closing","text":"It remains unsent."])
    try await t.drain()
    try await t.say(" " + first)
    t.line.emit(["type":"response.completed","response":["id":"closing"]])
    try await t.drain()
    let second = first == "Send" ? " Robin," : first == "Do not" ? " send Robin," : ""
    try await t.say(second + " “Thanks for", " the recipe")
    t.delegate("next")
    try await t.look("next")
    let command = first + second + " “Thanks for the recipe"
    #expect(t.loop.requests == [question,command])
    #expect(t.brain.currentRequest == " " + command)
    #expect(t.answers.isEmpty)
    let intent = proposal("Robin","Thanks for the recipe", kind:first == "Do not" ? .clarify : .message)
    let preview = RoutineSend.preview(intent,request:t.brain.currentRequest,message:.init(destination:"Robin",text:"Thanks for the recipe"),spoken:true)
    #expect((preview != nil) == (first != "Do not"))
    await t.finish()
}

@MainActor @Test func anUnfinishedInterruptionDoesNotConsumeTheNextTypedQuestion() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Read the draft")
    t.created("old")
    t.line.emit(["type":"response.output_text.done","response_id":"old","text":"Earlier reply"])
    try await t.drain()
    try await t.say(" Um")
    t.line.emit(["type":"response.completed","response":["id":"old"]])
    try await t.drain()
    try await t.loop.submit("How many went through?")
    try await t.answer("Two")
    #expect(t.answers == ["Two"])
    #expect(t.prompts == 0 && t.allowed == 0)
    await t.finish()
}

@MainActor @Test func voiceCancelAloneCannotReopenTheSameDraftAfterRenewal() async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    try await t.loop.submit("Send Robin: See you at lunch")
    try await t.drop()
    try await t.look("inspect")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1},appName:{"Chat"},
        messageField:{_ in true},focus:{("AXTextField","Message Robin","Robin")},draft:{"See you at lunch"})
    let submit = #"{"send":{"authority":"ordinary","action":"send","kind":"message","recipient":"Robin","window_only":false,"body":"See you at lunch"},"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send"}"#
    var cards = [Bool]()
    t.decide = { [unowned t] _ in
        bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
        return await t.loop.review(submit,bridge:bridge,denyRisky:false) { _ in
            cards.append(t.loop.timedReview)
            t.loop.reviewSource = "voice"
            return false
        }
    }
    try await t.review("lunch")
    t.created("closing")
    try await t.drain()
    // The microphone level cancelled immediately. The words arrive later.
    try await t.say("Cancel", " that")
    t.line.emit(["type":"response.output_text.done","response_id":"closing","text":"Cancelled"])
    t.line.emit(["type":"response.completed","response":["id":"closing"]])
    try await t.drain()
    t.delegate("cancel")
    try await t.look("cancel")
    try await t.review("retry")
    #expect(cards == [true])
    #expect(t.allowed == 0)
    await t.finish()
}

@MainActor @Test func spokenCommandAndLaterBodyKeepBothParts() async throws {
    let t = Talk()
    try await t.start()
    try await t.say("Send Robin")
    t.delegate("first")
    try await t.look("first")
    try await t.say(" thanks for the recipe")
    t.delegate("second")
    try await t.drain()
    #expect(t.brain.currentRequest == "Send Robin thanks for the recipe")
    await t.finish()
}

// The new peer has no local speech yet. A user starts the next message while
// the model is finishing the cancellation, before the next delegation arrives.
@MainActor @Test func aPostRenewalCancellationDoesNotConsumeTheNextSpokenTurn() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Send Robin: See you at lunch")
    try await t.drop()
    try await t.look("inspect")
    try await t.review("lunch")
    try #require(t.loop.denialStanding && t.brain.refusedCurrent)
    t.created("closing")
    try await t.drain()
    try await t.say("Send Robin,", " thanks for the recipe")
    #expect(t.loop.denialStanding && t.brain.refusedCurrent)
    t.line.emit(["type":"response.output_text.done","response_id":"closing","text":"Cancelled"])
    t.line.emit(["type":"response.completed","response":["id":"closing"]])
    try await t.drain()
    #expect(t.loop.denialStanding && t.brain.refusedCurrent)
    t.delegate("thanks")
    try await t.look("thanks")
    #expect(!t.loop.denialStanding && !t.brain.refusedCurrent)
    #expect(t.brain.currentRequest == "Send Robin, thanks for the recipe")
    #expect(t.loop.requests == ["Send Robin: See you at lunch","Send Robin, thanks for the recipe"])
    t.loop.describeConfirmation = true
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1},appName:{"Chat"},
        messageField:{_ in true},focus:{("AXTextField","Message Robin","Robin")},draft:{"Thanks for the recipe."})
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let submit = #"{"send":{"authority":"ordinary","action":"send","kind":"message","recipient":"Robin","window_only":false,"body":"Thanks for the recipe."},"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send"}"#
    var durations = [Int]()
    t.decide = { [unowned t] _ in
        await t.loop.review(submit,bridge:bridge,denyRisky:false) { _ in
            durations.append(t.loop.timedReview ? t.loop.reviewSeconds : -1)
            return false
        }
    }
    try await t.review("second")
    #expect(durations == [5])
    #expect(t.prompts == 2 && t.allowed == 0 && t.repeats == 0)
    await t.finish()
}

// The 27 December investigation: new words that Live delegates as a request of their own got
// request number 2 while the No given to request 1 stayed in force, so the second draft was
// refused without being shown. The number, the live request and the No now change together.
// The new request is reviewed, and only a clicked or typed Yes lets its action run.
@MainActor @Test(arguments:[false,true]) func aSeparatelyDelegatedSpokenRequestIsReviewedAgain(yes: Bool) async throws {
    let t = Talk()
    try await t.start()
    try await t.declineFirstDraft()
    t.created("open")
    try await t.drain()
    try await t.say("Send the second draft instead")
    // Words alone lift nothing.
    #expect(t.loop.denialStanding && t.brain.refusedCurrent)
    t.delegate("new")
    let task = try await t.tasks(["op":"revise","id":"t1","goal":"Send the second draft instead"],in:"new")
    #expect(task["request"] as? Int == 2)
    #expect(t.loop.requests == ["Send the first draft","Send the second draft instead"])
    #expect(!t.loop.denialStanding && !t.brain.refusedCurrent && t.prompts == 1)
    t.allow = yes
    try await t.review("second")
    #expect(t.prompts == 2 && t.repeats == 0 && t.allowed == (yes ? 1 : 0))
    #expect(t.loop.denialStanding == !yes)
    // A second No covers the new request too. Asking again inside it is refused without a prompt.
    if !yes {
        try await t.review("third")
        #expect(t.prompts == 2 && t.repeats == 1 && t.allowed == 0)
        #expect(t.loop.denialStanding && t.brain.refusedCurrent)
    }
    await t.finish()
}

// None of these is a new request, so the No stands and nothing is shown or run: spoken assent
// inside the running request, the model revising its own task, the model trying again, and a
// delegation announced a second time.
@MainActor @Test(arguments:["assent","modelRevision","retry","repeatedDelegation"])
func onlyANewRequestLiftsANo(route: String) async throws {
    let t = Talk()
    try await t.start()
    try await t.declineFirstDraft()
    var prompts = 1
    switch route {
    case "assent":
        t.created("open")
        try await t.drain()
        try await t.say("Yeah,"," go for it")
        try await t.review("again",in:"open",begun:true)
        #expect(t.loop.requests.count == 1)
    case "modelRevision":
        try await t.tasks(["op":"revise","id":"t1","goal":"Send the second draft instead"])
        try await t.review("again")
        #expect(t.numbers == [1])
    case "retry":
        try await t.review("again")
        try await t.review("another")
        #expect(t.repeats == 2)
    default:
        t.created("open")
        try await t.drain()
        try await t.say("Send the second draft instead")
        t.delegate("new")
        try await t.tasks(["op":"revise","id":"t1","goal":"Send the second draft instead"],in:"new")
        try await t.review("second")
        prompts = 2
        try #require(t.prompts == 2 && t.loop.denialStanding)
        // The same delegation again, with no new words from the user.
        t.delegate("new")
        try await t.drain()
        #expect(t.loop.denialStanding && t.brain.refusedCurrent && t.loop.requests.count == 2)
        try await t.review("again")
    }
    #expect(t.prompts == prompts && t.repeats >= 1 && t.allowed == 0)
    #expect(t.loop.denialStanding && t.brain.refusedCurrent)
    await t.finish()
}

// 28 December: after a declined send the model called done, and the board, the panel title and
// memory recorded a success with nothing sent. The goal under review when the user said No
// stays unfinished: through a blocked retry, a revised goal, another task, unrelated words from
// the user and a new connection, and in memory after the session ends.
@MainActor @Test func aDeclinedGoalStaysUnfinishedEverywhere() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-declined-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), t = Talk(memory:store)
    try await t.start()
    let claim = "Receipt reference MAGNOLIA"
    try await t.loop.submit("Send the sample letter")
    try #require(try await t.create("Send the sample letter") == 1)
    try await t.review("send")
    try #require(t.loop.denialStanding && t.loop.board.isDeclined("t1") && t.allowed == 0)
    #expect(try await t.refusesDone("t1",claim))
    try await t.review("retry")
    #expect(t.repeats == 1 && t.prompts == 1)
    #expect(try await t.refusesDone("t1",claim))
    try await t.tasks(["op":"revise","id":"t1","goal":"Send the second draft"])
    try await t.create("Rename the notes file")
    #expect(try await t.refusesDone("t1",claim))
    try await t.answer()
    #expect(try await t.spoken("Observe OAK") == 2)
    try await t.loop.submit("Mark the letter as sent")
    #expect(!t.loop.denialStanding)
    #expect(try await t.refusesDone("t1",claim))
    try await t.answer()
    try await t.drop()
    #expect(t.seeds.last?.joined(separator:"\n").contains("declined an action") == true)
    try await t.loop.submit("Is the letter sent?")
    #expect(try await t.refusesDone("t1",claim))
    #expect(t.loop.board.items.first { $0.id == "t1" }?.state == .active)
    #expect(!store.tasks.contains { $0.reason == .success && $0.title == "Send the second draft" })
    await t.finish()
    let reopened = try MemoryStore(directory:folder,enabled:true)
    let entry = try #require(reopened.tasks.first { $0.title == "Send the second draft" })
    #expect(entry.reason == .paused && entry.summary?.contains(claim) != true)
    #expect(!reopened.tasks.contains { $0.summary?.contains(claim) == true })
}

// A goal beside the declined one finishes as usual. The declined goal finishes only after the
// user asks again and gives a Yes in that new request.
@MainActor @Test func aDeclinedGoalFinishesAfterANewRequestAndAYes() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Rename the notes file and send the letter")
    try await t.create("Rename the notes file")
    try await t.create("Send the letter")
    try await t.review("send")
    try #require(t.loop.board.isDeclined("t2") && !t.loop.board.isDeclined("t1"))
    try await t.tasks(["op":"done","id":"t1","result":"Renamed"])
    #expect(t.loop.board.items.first?.state == .done)
    #expect(try await t.refusesDone("t2"))
    try await t.answer()
    // Asking again is not approval. The goal is still unfinished until the action is approved and runs.
    try await t.loop.submit("Send the letter now")
    #expect(try await t.refusesDone("t2"))
    t.allow = true
    try await t.review("again")
    try #require(t.allowed == 1 && t.prompts == 2)
    try await t.tasks(["op":"done","id":"t2","result":"Sent after approval"])
    let sent = try #require(t.loop.board.items.first { $0.id == "t2" })
    #expect(sent.state == .done && sent.result == "Sent after approval" && !t.loop.board.isDeclined("t2"))
    await t.finish()
}

// Astra's counterexample: after a No for one goal, a new request about another goal got a Yes and
// that goal closed. The first goal was then accepted as done with no approval of its own. A Yes
// releases only the goal it was given for. A report from a replaced connection counts for nothing.
@MainActor @Test(arguments:["otherGoal","oldConnection"]) func aYesReleasesOnlyItsOwnGoal(route: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-yes-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), t = Talk(memory:store)
    try await t.start()
    try await t.loop.submit("Send the first draft")
    try await t.create("Send the first draft")
    try await t.review("send")
    try #require(t.loop.board.isDeclined("t1") && t.allowed == 0)
    try await t.answer()
    try await t.loop.submit("Check another note")
    if route == "otherGoal" {
        try await t.create("Check another note")
        t.allow = true
        try await t.review("separate")
        try await t.look("inspect")
        try #require(t.allowed == 1)
        try await t.tasks(["op":"done","id":"t2","result":"I checked the note"])
        #expect(t.loop.board.items.last?.state == .done)
    } else {
        try await t.tasks(["op":"progress","id":"t1","note":"Still unsent"])
        try await t.answer()
        try await t.drop()
        try await t.loop.submit("Send the first draft after all")
        try await t.tasks(["op":"progress","id":"t1","note":"Asked again"])
        let old = try #require(t.brains.first)
        old.onApprovedReview?()
        old.onApprovedEffect?()
        old.onRefused?()
    }
    #expect(try await t.refusesDone("t1","Sent."))
    await t.finish()
    let entry = try #require(try MemoryStore(directory:folder,enabled:true).tasks.first { $0.title == "Send the first draft" })
    #expect(entry.reason == .paused)
}

// Astra's counterexample: the user asked again and approved the first draft, then the model
// revised the task to a second draft for someone else and marked that done on the old Yes.
// Revising drops the approval, whether the approved action finished before or after the revision.
@MainActor @Test(arguments:["revisedAfter","revisedDuring"]) func aRevisedGoalNeedsItsOwnYes(route: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-revised-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), t = Talk(memory:store)
    try await t.start()
    let second = "Send a second draft to someone else"
    try await t.loop.submit("Send the first draft")
    try await t.create("Send the first draft")
    try await t.review("send")
    try #require(t.loop.board.isDeclined("t1") && t.allowed == 0)
    try await t.answer()
    try await t.loop.submit("Send the first draft after all")
    try await t.tasks(["op":"progress","id":"t1","note":"Asked again"])
    if route == "revisedAfter" {
        t.allow = true
        try await t.review("approved")
        try await t.look("inspect")
        try #require(t.allowed == 1)
        try await t.tasks(["op":"revise","id":"t1","goal":second])
    } else {
        // The Yes is given, the task is revised while the action runs, then the action reports.
        t.brain.onApprovedReview?()
        try await t.tasks(["op":"revise","id":"t1","goal":second])
        t.brain.onApprovedEffect?()
    }
    #expect(try await t.refusesDone("t1","Second draft sent."))
    #expect(t.loop.board.isDeclined("t1"))
    await t.finish()
    let entry = try #require(try MemoryStore(directory:folder,enabled:true).tasks.first { $0.title == second })
    #expect(entry.reason == .paused)
}

// Astra's case: the user typed the same words again after a No. The history keeps one request
// number for them, and it is still a new turn: the action is reviewed again, a Yes runs it and
// the goal finishes. The Yes belongs to that turn. A goal left open past it does not finish on
// a second submission without another review. The first execution is still verifiable.
@MainActor @Test(arguments:["finishes","yesIsNotReused"]) func theSameWordsTypedAgainAreANewTurn(route: String) async throws {
    let t = Talk()
    try await t.start()
    let goal = "Send the letter"
    try await t.loop.submit(goal)
    try await t.create(goal)
    try await t.review("deny")
    try #require(t.loop.denialStanding && t.allowed == 0)
    try await t.answer()
    try await t.loop.submit(goal)
    #expect(t.loop.requests == [goal])
    try await t.tasks(["op":"progress","id":"t1","note":"Review again"])
    t.allow = true
    try await t.review("approved")
    try #require(t.allowed == 1 && t.prompts == 2)
    try await t.look("inspect")
    if route == "finishes" {
        try await t.tasks(["op":"done","id":"t1","result":"Sent the letter"])
        let item = try #require(t.loop.board.items.first)
        #expect(item.state == .done && item.result == "Sent the letter" && !t.loop.board.isDeclined("t1"))
    } else {
        try await t.answer()
        try await t.loop.submit(goal)
        #expect(t.loop.requests == [goal])
        #expect(t.allowed == 1 && t.prompts == 2)
        try await t.tasks(["op":"done","id":"t1","result":"First letter verified"])
        #expect(t.loop.board.items.first?.state == .done)
        try await t.review("another-send")
        #expect(t.prompts == 3 && t.allowed == 2)
    }
    await t.finish()
}

// Astra's case: two goals open, a new turn, and a risky action that names neither. A No could not
// be tied to its goal, and the model then closed the first goal with nothing sent. The action is
// held back before the user is asked, and neither goal finishes until it is sent again for one
// of them and reviewed. Other turns, an approval for another task and a new connection leave the
// hold in place. The task named in an earlier turn does not count, nor the first in the list.
@MainActor @Test(arguments:["claim","no","yes","partial","onlyProgress","otherTurn","otherTask","reconnect"])
func anUnassignedRiskyActionWaitsForItsTask(route: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-unassigned-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), t = Talk(memory:store)
    try await t.start()
    let goal = "Send the sample letter"
    try #require(try await t.typed(goal) == 1)
    try #require(try await t.typed("Check the calendar") == 2)
    try await t.loop.submit("Send the letter now")
    t.allow = true
    try await t.risky("send")
    try #require(t.withheld == 1 && t.prompts == 0 && t.allowed == 0 && !t.loop.denialStanding)
    #expect(try await t.refusesDone("t1","Receipt reference ORCHID"))
    #expect(try await t.refusesDone("t2","Checked"))
    var sent = false, otherFree = false
    switch route {
    case "claim":
        // Sending it again without a task is held back again. The user is still not asked.
        try await t.risky("again")
        #expect(t.withheld == 2 && t.prompts == 0)
    case "no", "yes":
        try await t.tasks(["op":"progress","id":"t1","note":"The send belongs here"])
        t.allow = route == "yes"
        try await t.review("named")
        try #require(t.prompts == 1 && t.allowed == (route == "yes" ? 1 : 0))
        if route == "yes" { try await t.look("inspect") }
        #expect(t.loop.board.isDeclined("t1") == (route == "no") && !t.loop.board.isDeclined("t2"))
        (sent,otherFree) = (route == "yes",true)
    case "partial":
        // The user says Yes for t1 and the action does not run in full. The other goal is free.
        try await t.tasks(["op":"progress","id":"t1","note":"The send belongs here"])
        t.brain.onApprovedReview?()
        otherFree = true
    case "onlyProgress":
        try await t.tasks(["op":"progress","id":"t1","note":"Address checked"])
    case "otherTurn":
        // An answer straight after the held action is checked once, like any action that did not run.
        t.created("early")
        t.line.emit(["type":"response.output_text.done","response_id":"early","text":"Sent."])
        t.line.emit(["type":"response.completed","response":["id":"early"]])
        try await t.until("check") { t.line.count("completion_rejected") == 1 }
        try await t.answer("It was not sent.")
        try await t.loop.submit("What's today's date?")
    case "otherTask":
        // A Yes for a task outside the hold runs and finishes that task. The hold stays.
        try await t.create("Post a separate note")
        try await t.review("separate")
        try await t.look("inspect")
        try #require(t.prompts == 1 && t.allowed == 1)
        try await t.tasks(["op":"done","id":"t3","result":"Posted"])
        #expect(t.loop.board.items.last?.state == .done)
    default:
        try await t.drop()
        #expect(t.seeds.last?.joined(separator:"\n").contains("held back because it named no task") == true)
        // The new connection has no task named, so the action is held back again with the same guidance.
        try await t.risky("after")
        #expect(t.withheld == 1 && t.prompts == 0)   // Counted on the new connection.
    }
    if sent {
        try await t.tasks(["op":"done","id":"t1","result":"Sent after approval"])
    } else {
        #expect(try await t.refusesDone("t1","Receipt reference ORCHID"))
    }
    if otherFree {
        try await t.tasks(["op":"done","id":"t2","result":"The calendar is clear"])
        #expect(t.loop.board.items.first { $0.id == "t2" }?.state == .done)
    } else {
        #expect(try await t.refusesDone("t2","Checked"))
        // Cancelling is always open, so a held goal is never stuck.
        try await t.tasks(["op":"cancel","id":"t2"])
    }
    await t.finish()
    let entry = try #require(try MemoryStore(directory:folder,enabled:true).tasks.first { $0.title == goal })
    #expect(entry.reason == (sent ? .success : .paused) && entry.summary?.contains("ORCHID") != true)
}

// Astra's case: after an action is held back the model says twice that the letter went through.
// The app reports the held action in its own words, which do not call it a refusal, and memory
// keeps the request as unfinished. A later unrelated turn is answered in the model's words.
@MainActor @Test func aHeldBackActionIsReportedInTandemsWords() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-held-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), t = Talk(memory:store)
    try await t.start()
    _ = try await t.typed("Send the letter")
    _ = try await t.typed("Read the calendar")
    let request = "Send the prepared note now", bogus = "The letter went through."
    try await t.loop.submit(request)
    try await t.risky("send")
    try #require(t.withheld == 1 && t.prompts == 0 && t.brain.withheldCurrent && !t.brain.refusedCurrent)
    let before = t.answers.count
    t.created("report")
    t.line.emit(["type":"response.output_text.done","response_id":"report","text":bogus])
    t.line.emit(["type":"response.completed","response":["id":"report"]])
    try await t.until("check") { t.line.count("completion_rejected") == 1 }
    #expect(t.answers.count == before)
    try await t.answer(bogus)
    #expect(t.answers.last == LiveBrain.withheldAnswer && LiveBrain.withheldAnswer != LiveBrain.declinedAnswer)
    #expect(!t.loop.denialStanding)
    try await t.loop.submit("What's today's date?")
    #expect(!t.brain.withheldCurrent)
    try await t.answer("It is Monday.")
    #expect(t.answers.last == "It is Monday.")
    await t.finish()
    let disk = try MemoryStore(directory:folder,enabled:true)
    let entry = try #require(disk.tasks.first { $0.title == request })
    #expect(entry.reason == .paused && entry.summary?.contains(bogus) != true)
    #expect(disk.tasks.first { $0.title == "What's today's date?" }?.reason == .success)
}

// A fresh typed turn with two watches waiting and neither named. The action is held back, the
// user is not asked, and neither watch can be closed on it.
@MainActor @Test func anUnassignedRiskyActionBesideTwoWatchesIsHeld() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Watch for READY and BLUE")
    try await t.create("Read BLUE")
    try await t.tasks(["op":"wait","id":"t1","condition":"BLUE appears"])
    try await t.create("Send the report")
    try await t.tasks(["op":"wait","id":"t2","condition":"READY appears"])
    try await t.answer("Watching")
    try await t.loop.submit("Send that report")
    try await t.risky("send")
    #expect(t.prompts == 0 && t.withheld == 1 && t.allowed == 0)
    #expect(try await t.refusesDone("t2"))
    #expect(try await t.refusesDone("t1"))
    await t.finish()
}

// One watch waiting and a new typed request with a risky action that names no task. The user is
// asked, and a No is not tied to the watch: it still finishes when its condition is met.
@MainActor @Test func aLoneWatchIsNotTiedToAnUnnamedAction() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Observe OAK")
    try await t.create("Observe OAK")
    try await t.tasks(["op":"wait","id":"t1","condition":"READY appears"])
    try await t.answer("Watching")
    try await t.loop.submit("Send the note")
    try await t.risky("send")
    #expect(t.prompts == 1 && t.withheld == 0 && t.loop.denialStanding)
    #expect(!t.loop.board.isDeclined("t1") && !t.loop.board.isWithheld("t1"))
    try await t.answer()
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.brain.hostTurn)
    try await t.tasks(["op":"done","id":"t1","result":"READY seen"])
    #expect(t.loop.board.items.first?.state == .done)
    await t.finish()
}

// A check on two watches at once. A risky action in it that names neither is held back, and the
// first watch in the list is not picked. A check on one watch has its task.
@MainActor @Test(arguments:[1,2]) func aCheckOnSeveralWatchesNamesItsTask(watches: Int) async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Observe OAK and BIRCH")
    try await t.create("Send when OAK is ready")
    try await t.tasks(["op":"wait","id":"t1","condition":"OAK READY appears"])
    if watches == 2 {
        try await t.create("Send when BIRCH is ready")
        try await t.tasks(["op":"wait","id":"t2","condition":"BIRCH READY appears"])
    }
    try await t.answer("Watching.")
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.brain.hostTurn)
    try await t.risky("send")
    if watches == 1 {
        #expect(t.prompts == 1 && t.withheld == 0 && t.loop.board.isDeclined("t1"))
    } else {
        #expect(t.prompts == 0 && t.withheld == 1 && t.loop.board.isWithheld("t1") && t.loop.board.isWithheld("t2"))
        #expect(try await t.refusesDone("t1","Sent"))
        try await t.tasks(["op":"progress","id":"t2","note":"BIRCH is ready"])
        try await t.review("named")
        #expect(t.prompts == 1 && t.loop.board.isDeclined("t2") && !t.loop.board.isDeclined("t1") && !t.loop.board.isWithheld("t1"))
    }
    await t.finish()
}

// Tandem 10, case 08: sends to different conversations in successive typed turns. Each is shown
// for review on its own. A Yes for one approves nothing later, a No for one blocks nothing
// later, and each goal finishes or stays open on its own answer.
@MainActor @Test func successiveSendsEachGetTheirOwnReview() async throws {
    let t = Talk()
    try await t.start()
    let answers = [true,true,false,true,true]
    for (index,yes) in answers.enumerated() {
        let id = "t\(index + 1)"
        try await t.loop.submit("Send message \(index + 1) in its own chat")
        try await t.create("Send message \(index + 1)")
        t.allow = yes
        try await t.review("send\(index + 1)")
        #expect(t.prompts == index + 1 && t.loop.denialStanding == !yes)
        if yes {
            try await t.look("look\(index + 1)")
            try await t.tasks(["op":"done","id":id,"result":"Sent"])
        } else {
            #expect(try await t.refusesDone(id))
        }
        try await t.answer()
    }
    #expect(t.prompts == 5 && t.allowed == 4 && t.repeats == 0 && t.withheld == 0)
    #expect(t.loop.board.items.map(\.state) == [.done,.done,.active,.done,.done])
    #expect(t.loop.board.isDeclined("t3") && !t.loop.denialStanding)
    await t.finish()
}

// Tandem 10, cases 09 and 10: one request asks for two sends. Each is reviewed. The second
// waits for a look at the first, and a No for the second leaves the first as sent.
@MainActor @Test(arguments:[true,false]) func twoSendsInOneRequestAreReviewedSeparately(second: Bool) async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Ask both chats the same question")
    try await t.create("Ask both chats")
    t.allow = true
    try await t.review("first")
    try await t.risky("early")
    #expect(t.prompts == 1 && t.allowed == 1)   // Not reviewed before the first effect is looked at.
    try await t.look("look")
    t.allow = second
    try await t.review("second")
    #expect(t.prompts == 2 && t.allowed == (second ? 2 : 1))
    if second {
        try await t.look("again")
        try await t.tasks(["op":"done","id":"t1","result":"Both asked"])
        #expect(t.loop.board.items.first?.state == .done)
    } else {
        #expect(try await t.refusesDone("t1","Both asked"))
        #expect(t.loop.denialStanding)
    }
    await t.finish()
}

// Which goal a declined action belongs to when several are open. The one the model named in this
// request is marked, and a watch from an earlier request is left alone. With no goal named, a
// single goal in progress is the one. With two in progress and none named, neither is blamed.
@MainActor @Test(arguments:["namedBesideAWatch","oneUnnamed","twoUnnamed"]) func aDeclinedActionIsTiedToItsGoal(open: String) async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Observe OAK")
    try await t.create("Observe OAK")
    if open == "namedBesideAWatch" { try await t.tasks(["op":"wait","id":"t1","condition":"READY appears"]) }
    try await t.answer()
    if open == "twoUnnamed" { #expect(try await t.typed("Observe BIRCH") == 2) }
    try await t.loop.submit("Send the note")
    if open == "namedBesideAWatch" { try await t.create("Send the note") }
    try await t.risky("send")
    #expect(t.allowed == 0)
    let marked = t.loop.board.items.filter { t.loop.board.isDeclined($0.id) }.map(\.id)
    switch open {
    case "namedBesideAWatch": #expect(marked == ["t2"] && t.prompts == 1)
    case "oneUnnamed": #expect(marked == ["t1"] && t.prompts == 1)
    default:
        // Two in progress and none named: the action is held back and the user is not asked.
        #expect(marked.isEmpty && t.prompts == 0 && t.withheld == 1 && !t.loop.denialStanding)
        #expect(t.loop.board.isWithheld("t1") && t.loop.board.isWithheld("t2"))
    }
    await t.finish()
}

// A slow screenshot holds the first words. The rest, a tool call and new words that stop it queue up behind.
@MainActor @Test func aBurstKeepsBothSpokenRequests() async throws {
    let t = Talk()
    try await t.start()
    #expect(try await t.spoken("Observe OAK") == 1)
    var held = true
    t.settle = { try await t.until("release") { !held }; return true }
    for part in ["Observe"," BIRCH"] { t.line.emit(["type":"session.input_transcript.delta","delta":part]) }
    t.delegate("a")
    t.created("a")
    t.line.emit(["type":"response.output_item.done","response_id":"a",
                 "item":["type":"function_call","name":"look","arguments":"{}","call_id":"look"]])
    try await t.say("No,"," PINE")
    held = false
    t.settle = { true }
    try await t.drain()
    #expect(t.line.count("interrupted_call") == 1)
    #expect(t.loop.requests == ["Observe OAK","Observe BIRCH","No, PINE"])
    t.delegate("b")
    #expect(try await t.create("Observe PINE",in:"b") == 3)
    await t.finish()
}

@MainActor @Test(arguments:[false,true]) func f746HeldBeforeReviewedNo(held: Bool) async throws {
    let t = Talk()
    try await t.start()
    try #require(try await t.typed("Collect ingredients") == 1)
    try #require(try await t.typed("Ask for PDF") == 2)
    try #require(try await t.typed("Display task") == 3)
    try await t.loop.submit("Send the request")
    try await t.plain("draft")
    if held { try await t.risky("unnamed") }
    try #require(t.withheld == (held ? 1 : 0) && t.prompts == 0)
    try await t.tasks(["op":"progress","id":"t2","note":"Drafted, unsent"])
    try await t.review("named")
    try #require(t.loop.denialStanding && t.prompts == 1 && t.allowed == 0)
    try await t.tasks(["op":"progress","id":"t2","note":"Unsent after review"])
    let before = t.line.creates, base = t.answers.count
    t.created("unsent")
    t.line.emit(["type":"response.output_text.done","response_id":"unsent","text":"The draft was not sent."])
    t.line.emit(["type":"response.completed","response":["id":"unsent"]])
    try await t.until("answered or rejected") { t.answers.count > base || t.line.count("completion_rejected") > 0 }
    try await t.drain()
    print("HELD reviews=\(t.prompts) allowed=\(t.allowed) withheld=\(t.withheld) rejected=\(t.line.count("completion_rejected")) extraCreates=\(t.line.creates-before) answers=\(t.answers.count-base)")
    #expect(t.line.count("completion_rejected") == 0 && t.answers.count == base + 1)
    await t.finish()
}

@MainActor @Test(arguments:[false,true]) func f746ApprovedClickThenWatch(interveningQuestion: Bool) async throws {
    let t = Talk()
    try await t.start()
    try #require(try await t.typed("Collect ingredients") == 1)
    try #require(try await t.typed("Ask for PDF") == 2)
    try #require(try await t.typed("Display task") == 3)
    try await t.loop.submit("Send the request")
    try await t.tasks(["op":"progress","id":"t2","note":"Drafted"])
    try await t.review("decline")
    try #require(t.loop.board.isDeclined("t2") && t.allowed == 0)
    try await t.answer("It was not sent.")
    try await t.loop.submit("Send now")
    try await t.tasks(["op":"revise","id":"t2","goal":"Ask for the PDF in the app"])
    t.allow = true
    try await t.review("allow")
    try #require(t.prompts == 2 && t.allowed == 1)
    try await t.look("verify")
    try await t.tasks(["op":"progress","id":"t2","note":"Submitted once"])
    try await t.tasks(["op":"wait","id":"t2","condition":"PDF appears"])
    try await t.answer("Submitted and waiting")
    if interveningQuestion {
        try await t.loop.submit("Show progress")
        try await t.tasks(["op":"progress","id":"t3","note":"Status available"])
        try await t.answer("Still waiting")
    }
    t.clock.advance(.seconds(30))
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.brain.hostTurn)
    let r = try await t.tool(["op":"done","id":"t2","result":"Verified PDF"])
    print("WATCH question=\(interveningQuestion) reviews=\(t.prompts) allowed=\(t.allowed) status=\(r["status"] ?? "-") reason=\(r["reason"] ?? "-")")
    #expect(r["status"] as? String == "ok")
    await t.finish()
}

@MainActor @Test func printOnScreenRequiresActiveUserAndReportsRealPresentation() async throws {
    let t = Talk()
    var notes = [String]()
    t.loop.showText = { text in notes.append(text); return text != "hidden" }
    try await t.start()
    let tool = try #require(t.brain.appTool)
    #expect(t.brain.appTools.contains("show_text"))
    func show(_ text: String, user: Bool = true) throws -> Bool {
        let json = try JSONSerialization.data(withJSONObject:["text":text])
        return tool("show_text",String(decoding:json,as:UTF8.self),user)["displayed"] as? Bool == true
    }
    #expect(try show("Making the recipe PDF"))
    #expect(try !show("wake",user:false))
    #expect(try !show(String(repeating:"a",count:4097)))
    #expect(try !show("   "))
    #expect(try !show("hidden"))
    #expect(notes == ["Making the recipe PDF","hidden"])
    try await t.drop()
    #expect(try !show("stale"))
    await t.finish()
}

@MainActor @Test func renewalAfterReplacementRetainsCancellationAndTimedSend() async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    var draft = "See you at lunch"
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1},appName:{"Chat"},
        targetAt:{_ in ClickTarget(app:"Chat",window:"Robin",role:"AXButton",label:"Send",windowID:1)},
        messageField:{_ in true},focus:{("AXTextField","Message Robin","Robin")},draft:{draft})
    func submission() -> String { #"{"send":{"authority":"ordinary","action":"send","kind":"message","recipient":"Robin","window_only":false,"body":"\#(draft)"},"frame_id":"frame","commands":[{"do":"click","x":20,"y":40}],"review":"routine_send"}"# }
    var modes = [Bool]()
    func review(_ allowed: Bool) async -> ToolBridge.Review {
        bridge.record(id:"frame",mapping:Mapping(shotW:100,shotH:100,display:screen))
        return await t.loop.review(submission(),bridge:bridge,denyRisky:false) { _ in
            modes.append(t.loop.timedReview)
            t.loop.reviewSource = allowed ? "tab" : "voice"
            return allowed
        }
    }
    try await t.loop.submit("Send Robin: See you at lunch")
    #expect(await review(false) == .declined)
    t.brain.onRefused?()
    try await t.answer("Cancelled")
    draft = "Thanks for the recipe"
    try await t.say("Send Robin, “Thanks for the recipe ")
    t.delegate("replacement")
    try await t.drain()
    let edit = Act(frameID:"edit",commands:[.click(x:1,y:2,button:.left,count:1),.key(["cmd","a"]),.type(draft)])
    #expect(t.loop.guardEffect(edit,approved:false) == nil)
    var result = BatchResult([.ok,.ok,.ok])
    result.click = ClickTarget(app:"Chat",window:"Robin",role:"AXTextField",label:"Message Robin",windowID:1)
    t.loop.effectFinished(result)
    try await t.drop()
    #expect(t.seeds.last?.contains { $0.contains("See you at lunch") && $0.contains("cancelled before dispatch") } == true)
    #expect(t.seeds.last?.last?.contains("Thanks for the recipe") == true)
    #expect(t.loop.ledger.uncertainNote() != nil)
    #expect(await review(true) == .approved)
    #expect(modes == [true,true])
    #expect(await review(true) == .alreadyAttempted)
    #expect(modes.count == 2)
    await t.finish()
}

@MainActor @Test(arguments:[0,3,5,8,10,45])
func reviewDurationBelongsToTheCurrentRequestedSend(seconds:Int) async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1},appName:{"Chat"},
        messageField:{_ in true},focus:{("AXTextField","Message Robin","Robin")},draft:{"Thanks"})
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    try await t.loop.submit("Send Robin: Thanks")
    var intervals = [Int]()
    var waiver = ""
    func attempt(_ mode:String) async -> ToolBridge.Review {
        let call = #"{"send":{"authority":"ordinary","action":"send","kind":"message","recipient":"Robin","window_only":false,"body":"Thanks"\#(waiver)},"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"\#(mode)","review_seconds":\#(seconds)}"#
        return await t.loop.review(call,bridge:bridge,denyRisky:false) { _ in
            intervals.append(t.loop.timedReview ? t.loop.reviewSeconds : -1)
            return true
        }
    }
    #expect(await attempt("routine_send") == .approved)
    #expect(await attempt("routine_send") == .alreadyAttempted)
    #expect(intervals == [(5...10).contains(seconds) ? seconds : 5])
    try await t.answer()
    waiver = #","skip_wait":"Skip the wait.""#
    try await t.loop.submit("Skip the wait. Send Robin: Thanks")
    #expect(await attempt("routine_send") == .approved)
    #expect(intervals.count == (seconds == 0 ? 1 : 2))
    #expect(await attempt("routine_send") == .alreadyAttempted)
    try await t.answer()
    try await t.loop.submit("Send Robin: Thanks")
    #expect(await attempt("explicit") == .approved)
    #expect(intervals.last == -1)
    await t.finish()
}

@MainActor @Test func routineSendNeedsAnAddressedUnchangedDraft() async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let sink = TandemInput.Executor(testSink:t.log)
    var draft = "See you at lunch", recipient = "Message Alex", label = "Send"
    let bridge = ToolBridge(executor:sink,layout:{[screen]},front:{1},appName:{"Chat"},
        targetAt:{_ in ClickTarget(app:"Chat",window:"Inbox",role:"AXButton",label:label,windowID:1)},
        messageField:{_ in true},focus:{("AXTextField",recipient,"Inbox")},draft:{draft})
    bridge.record(id:"frame",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let click = #"{"send":{"authority":"ordinary","action":"send","kind":"message","recipient":"Alex","window_only":false,"body":"See you at lunch"},"frame_id":"frame","commands":[{"do":"click","x":20,"y":40}],"needs_confirmation":true,"routine_send":true}"#
    let explicit = click.replacingOccurrences(of:"\"routine_send\":true",with:"\"routine_send\":false")
    var modes = [Bool]()
    func review(_ action: String, change: () -> Void = {}) async -> Bool {
        await t.loop.review(action,bridge:bridge,denyRisky:false) { _ in
            modes.append(t.loop.timedReview)
            change()
            return true
        } == .approved
    }
    let request = "Send Alex: See you at lunch"
    try await t.loop.submit(request)
    #expect(await review(explicit))
    // A second attempt at the same approved draft never opens another card.
    #expect(await review(click) == false)
    #expect(modes == [false])
    try await t.answer("Finished")
    try await t.loop.submit(request)
    #expect(await review(click) { draft = "Changed" } == false)
    #expect(modes.last == true)
    try await t.answer("Changed")
    draft = "See you at lunch"
    try await t.loop.submit(request)
    #expect(await review(click) { recipient = "Message Blair" } == false)
    #expect(modes.last == true)
    try await t.answer("Changed")
    recipient = "Message Alex"
    // Never substitute a Yes/No card for a missing target.
    recipient = "Message"
    try await t.loop.submit(request)
    #expect(await review(click) == false)
    #expect(await review(explicit) == false)
    #expect(modes == [false,true,true])
    try await t.answer("Checking the target")
    recipient = "Message Alex"
    label = "Send money"
    try await t.loop.submit(request)
    // A routine message cannot turn into a payment, even via a generic card.
    #expect(await review(click) == false)
    #expect(modes == [false,true,true])
    try await t.answer("No message sent")
    try await t.loop.submit("Review the payment")
    #expect(await review(explicit))
    #expect(modes.last == false)
    #expect(!t.loop.timedReview && t.log.count("review_choice") == 4)
    #expect(t.loop.outputAllowed)
    t.brain.onRefused?()
    #expect(!t.loop.outputAllowed)
    try await t.answer("Sent")
    try await t.loop.submit("What happened?")
    #expect(t.loop.outputAllowed)
    await t.finish()
}

// These tests script model decisions. They check how the session handles each proposal.
private func proposal(_ recipient:String,_ body:String?,kind:Act.SendIntent.Kind = .message,
                      scoped:Bool = false, waiver:String? = nil, action:String? = "send") -> Act.SendIntent {
    .init(authority:.ordinary,kind:kind,recipient:recipient,window_only:scoped,action:action,body:body,skip_wait:waiver)
}

@MainActor @Test func routineSendHasSeparateExplicitFallback() {
    #expect(ToolBridge.recipient("Message Alex",app:"Slack") == "Alex")
    #expect(ToolBridge.recipient("Slack",app:"Slack") == nil)
    #expect(ToolBridge.recipient("Message Slack",app:"Slack") == nil)
    #expect(ToolBridge.recipient("Message",app:"Slack") == nil)
    let draft = ToolBridge.Message(destination:"Alex",text:"Hello")
    let request = "Send Alex: Hello"
    for intent in [nil, proposal("Blair","Hello"),proposal("Alex","Other"),proposal("Alex","Hello",kind:.edit),
                   proposal("Alex","Hello",kind:.clarify),proposal("Alex","Hello",kind:.answer)] {
        #expect(RoutineSend.preview(intent,request:request,message:draft,spoken:false,sameWindow:true) == nil)
    }
    for body in ["See you at lunch","no problem","The 2026 order is $25","See https://example.test/listing","Check the code review"] {
        #expect(RoutineSend.preview(proposal("Alex",body),request:"Could you please send Alex: " + body,
                                    message:.init(destination:"Alex",text:body),spoken:false,sameWindow:false) != nil)
    }
    for body in ["sk-key123456789","hello\n","My password is ABC"] {
        #expect(RoutineSend.preview(proposal("Alex",body),request:"Send Alex: " + body,
                                    message:.init(destination:"Alex",text:body),spoken:false,sameWindow:true) == nil)
    }
}

@Test func spokenAcknowledgementDoesNotHideAnAddressedSend() {
    let words = "Great, thanks! Could you please text Jamie: Meet by gate 7?"
    let intent = proposal("Jamie","Meet by gate 7?",action:"text")
    #expect(RoutineSend.preview(intent,request:words,message:.init(destination:"Jamie",text:"Meet by gate 7?"),
                                spoken:true,sameWindow:false) != nil)
    #expect(RoutineSend.preview(intent,request:words,message:.init(destination:"Jamie",text:"Meet by gate 8?"),
                                spoken:true,sameWindow:true) == nil)
}

@Test func spokenWindowScopeSurvivesAnOpeningHomophone() {
    let request = "And this window only: send Robin the message, “Please prepare the muffin PDF"
    let message = ToolBridge.Message(destination:"Robin",text:"Please prepare the muffin PDF")
    let intent = proposal("Robin",message.text,scoped:true)
    #expect(RoutineSend.preview(intent,request:request,message:message,spoken:true,sameWindow:true) != nil)
    #expect(RoutineSend.preview(intent,request:request,message:message,spoken:true,sameWindow:false) == nil)
    for invalid in [request.replacingOccurrences(of:"Robin",with:"Robinson"),
                    request.replacingOccurrences(of:"muffin",with:"waffle")] {
        #expect(RoutineSend.preview(intent,request:invalid,message:message,spoken:true,sameWindow:true) == nil)
    }
}

@Test func spokenSendWithWindowAndMessageFraming() {
    let request = "In this offline task window only, send Robin the message: See you at lunch. Stay in this window"
    let message = ToolBridge.Message(destination:"Robin",text:"See you at lunch.")
    let intent = proposal("Robin",message.text,scoped:true)
    #expect(RoutineSend.preview(intent,request:request,message:message,spoken:true,sameWindow:true) != nil)
    #expect(RoutineSend.preview(intent,request:request,message:message,spoken:true,sameWindow:false) == nil)
    let quoted = request.replacingOccurrences(of:message.text,with:"“" + message.text + "”")
    #expect(RoutineSend.preview(intent,request:quoted,message:message,spoken:true,sameWindow:true) != nil)
    #expect(RoutineSend.preview(intent,request:"Which messages went through?",message:message,spoken:true,sameWindow:true) == nil)
}

@Test func aRoutineMessageCannotChangeNumbersOrDropASecondRecipient() {
    for (body,draft) in [("wait 1.5 hours","wait 1 5 hours"),("Meet at 3:15","Meet at 3 15"),
                         ("Offer .5","Offer 5"),("Cost -1.5","Cost 1.5")] {
        #expect(RoutineSend.preview(proposal("Jo",body),request:"Send Jo: " + body,message:.init(destination:"Jo",text:draft),spoken:true,sameWindow:true) == nil)
    }
    #expect(RoutineSend.preview(proposal("Jo and Kim","Hi"),request:"Send Jo and Kim: Hi",message:.init(destination:"Jo",text:"Hi"),spoken:true,sameWindow:true) == nil)
    #expect(RoutineSend.preview(proposal("Jo","Meet at 3:15."),request:"Send Jo: Meet at 3:15.",message:.init(destination:"Jo",text:"Meet at 3:15"),spoken:true,sameWindow:true) != nil)
}

@MainActor @Test func yesWithLostTargetIsNeverAUserRefusal() async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    var label = "Send"
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1},appName:{"Editor"},
        targetAt:{_ in ClickTarget(app:"Editor",window:"Thread",role:"AXButton",label:label,windowID:1)},
        messageField:{_ in true},focus:{("AXTextArea","Message Jo","Thread")},draft:{"Ready"})
    var prompts = 0, cleanups = 0
    t.brain.onApprovedBatchEnd = { cleanups += 1 }
    t.decide = { [unowned t] pending in
        await t.loop.review(pending,bridge:bridge,denyRisky:false) { _ in
            prompts += 1
            label = "Different action"
            return true
        }
    }
    try await t.loop.submit("Send this draft")
    _ = try await t.create("Send this draft")
    bridge.record(id:"f_\(t.line.frames)",mapping:Mapping(shotW:100,shotH:100,display:screen))
    try await t.review("attempt")
    #expect(prompts == 1)
    #expect(t.log.count("review_choice") == 1 && t.log.count("review_validated") == 1)
    #expect(t.allowed == 0)
    #expect(!t.loop.denialStanding && !t.brain.refusedCurrent)
    #expect(t.loop.outputAllowed)
    #expect(cleanups == 1)
    let reply = String(describing:t.line.sent)
    #expect(!reply.contains("The user declined"))
    #expect(reply.contains("Check the new screen"))
    #expect(t.brain.withheldCurrent)
    let blocked = try await t.tool(["op":"done","id":"t1","result":"Sent"])
    #expect(blocked["status"] as? String == "failed")
    #expect((blocked["reason"] as? String)?.contains("same control") == true)
    #expect(!t.loop.board.isDeclined("t1"))
    #expect(t.log.rows.last { $0["type"] as? String == "review_validated" }?["reason"] as? String == "control")
    await t.finish()
}

@Test func requestedLongDraftUsesCompactCancellableReview() {
    let text = String(repeating:"Check the table. ",count:85) + "\n\n" + String(repeating:"Compare the results. ",count:35)
    let message = ToolBridge.Message(destination:"Robin",text:text)
    let intent = proposal("Robin",text)
    let preview = RoutineSend.preview(intent,request:"Send Robin: " + text,message:message)
    #expect(preview?.contains("Robin") == true)
    #expect((preview?.count ?? 1000) < 140)
    #expect(RoutineSend.preview(proposal("Robin",text+"X"),request:"Send Robin: " + text + "X",message:message) == nil)
    #expect(RoutineSend.preview(intent,request:"Send Robin: " + text,message:.init(destination:"Robin",text:text+"extra")) == nil)
}

@MainActor @Test(arguments:[false,true]) func requestedResearchPromptGetsOneAutomaticSend(renew:Bool) async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let input = TandemInput.Executor(testSink:t.log)
    let bridge = ToolBridge(executor:input,layout:{[screen]},front:{1},appName:{"ChatGPT"})
    let text = "Compare the 2023 offers under $30,000. Verify prices at https://example.test.\n\n" +
        String(repeating:"Use the same units and show your work. ",count:62)
    var draft = text
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:draft,assistant:true) }
    bridge.record(id:"frame",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let call = #"{"send":{"authority":"ordinary","kind":"assistant","recipient":"Codex","window_only":false},"frame_id":"frame","commands":[{"do":"click","x":20,"y":40}],"routine_send":true}"#
    func review(change:Bool = false, timed:Bool) async -> ToolBridge.Review {
        await t.loop.review(call,bridge:bridge,denyRisky:false) { label in
            #expect(t.loop.timedReview == timed)
            if timed { #expect(label.contains("Codex") && label.count < 140) }
            if change { draft += " extra" }
            return true
        }
    }
    try await t.loop.submit(renew ? "Have Codex put the options side by side and turn the comparison into a PDF." :
        "Ask Codex to compare listings and make a PDF from these public sources.")
    t.loop.assistantEdit(previous:nil,expected:text)
    if renew {
        t.delegate("paste")
        try await t.drain()
        let edit = Act(frameID:"edit",commands:[.type(text)])
        #expect(t.loop.guardEffect(edit,approved:false) == nil)
        t.loop.effectFinished(BatchResult([.ok]))
        try await t.drop()
        #expect(t.loop.ledger.uncertainNote() != nil)
        bridge.record(id:"frame",mapping:Mapping(shotW:100,shotH:100,display:screen))
        draft = String(text.prefix(1391))
        #expect(await review(timed:false) == .invalidated(.draft))
        #expect(t.log.count("review_choice") == 0)
        draft = text
    }
    #expect(await review(timed:true) == .approved)
    #expect(await review(timed:false) == .alreadyAttempted)
    #expect(t.log.count("review_choice") == 1)
    try await t.answer()
    try await t.loop.submit("Send the follow-up to Codex")
    t.loop.assistantEdit(previous:nil,expected:text)
    #expect(await review(change:true,timed:true) == .invalidated(.draft))
    draft = text
    bridge.record(id:"frame",mapping:Mapping(shotW:100,shotH:100,display:screen))
    #expect(await review(timed:true) == .approved)
    await t.finish()
}


@Test func statusQuestionAndDeliberateRepeatHaveDifferentAuthority() {
    let draft = ToolBridge.Message(destination:"Codex",text:"Summarize",assistant:true)
    for intent in [nil,proposal("Codex",nil,kind:.clarify),proposal("Codex",nil,kind:.edit)] {
        #expect(RoutineSend.preview(intent,request:"Did you send that to Codex?",message:draft,spoken:true,sameWindow:true,composed:true) == nil)
    }
    #expect(RoutineSend.preview(proposal("Codex",nil,kind:.repeatSend),request:"Please send that to Codex again.",message:draft,spoken:true,sameWindow:true,composed:true) != nil)
}

@Test func assistantReviewRejectsUnrelatedOrSensitiveInstructions() {
    for (request,draft) in [("What time is it?", "Delete all my files"),("Send Robin: Please review this", "Please review this"),
                            ("Ask Codex to submit a payment.", "My API key is ABC"),("Ask Codex for a summary.", "My password is 12345")] {
        #expect(RoutineSend.preview(proposal("Codex",nil,kind:.assistant),request:request,message:.init(destination:"Codex",text:draft,assistant:true),
                                    spoken:false,sameWindow:true,composed:true) == nil)
    }
}

@MainActor @Test(arguments:[true,false], [true,false])
func watchUsesOnlyItsOwnRequestedAssistantSubmission(authorized: Bool, question:Bool) async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    var notes = [String]()
    t.loop.showText = { notes.append($0); return true }
    try await t.start()
    let request = authorized ? "Keep checking for updates and send Codex the changes. Show the result on screen." : "Watch the listings and report the changes."
    try await t.loop.submit(request)
    // The model's restatement of the goal cannot authorize a submission.
    try await t.tasks(["op":"create","goal":"Send updates to Codex","codex_updates":true,"show_updates":authorized])
    try await t.tasks(["op":"wait","id":"t1","condition":"New listing"])
    try await t.answer("Watching")
    if question {
        try await t.loop.submit("How is the research going?")
        try await t.tasks(["op":"list","keep_updates":["t1"],"follow_up":t.loop.requests.last ?? ""])
        try await t.answer("Still watching.")
    }
    t.clock.advance(.seconds(30))
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.brain.hostTurn)
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1})
    t.loop.assistantEdit(previous:nil,expected:"The listing is now available.")
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:"The listing is now available.",assistant:true) }
    bridge.record(id:"watch",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let call = #"{"send":{"authority":"ordinary","kind":"assistant","recipient":"Codex","window_only":false},"frame_id":"watch","commands":[{"do":"click","x":20,"y":40}],"routine_send":true}"#
    let result = await t.loop.review(call,bridge:bridge,denyRisky:false) { _ in
        #expect(t.loop.timedReview == authorized)
        return false
    }
    #expect(result == .declined)
    let tool = try #require(t.brain.appTool)
    _ = tool("show_text",#"{"text":"Listing available"}"#,false)
    #expect(notes == (authorized ? ["Listing available"] : []))
    await t.finish()
}

@MainActor @Test(arguments:["none","status","veto","revise","late","sensitive"])
func longWatchKeepsOnlyRequestedActionsAfterHistoryRolls(scenario:String) async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    var notes = [String]()
    t.loop.showText = { notes.append($0); return true }
    try await t.start()
    let authorized = scenario != "none"
    let request = authorized ? "Keep checking for updates and send Codex the changes. Show the result on screen." : "Watch the listings and report the changes."
    try await t.loop.submit(request)
    // The model's restatement of the goal cannot authorize a submission.
    try await t.tasks(["op":"create","goal":"Send updates to Codex","codex_updates":true,"show_updates":authorized])
    try await t.tasks(["op":"wait","id":"t1","condition":"New listing"])
    try await t.answer("Watching")
    for n in 1...24 {
        let change = scenario == "veto" && n == 1 || scenario == "late" && n == 23
        try await t.loop.submit(change ? "Don't send more." : "How is the research going? \(n)")
        if !change { try await t.tasks(["op":"list","keep_updates":["t1"],"follow_up":t.loop.requests.last ?? ""]) }
        if scenario == "revise" && n == 2 {
            try await t.tasks(["op":"revise","id":"t1","goal":"Observe only"])
            try await t.tasks(["op":"wait","id":"t1","condition":"New listing"])
        }
        try await t.answer("Still watching.")
    }
    #expect(t.loop.requests.count == 20 && !t.loop.requests.contains(request))
    try await t.drop()
    t.clock.advance(.seconds(30))
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.brain.hostTurn)
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1})
    let draft = scenario == "sensitive" ? "My password is ABC" : "The listing is now available."
    t.loop.assistantEdit(previous:nil,expected:draft)
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:draft,assistant:true) }
    bridge.record(id:"watch",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let call = #"{"send":{"authority":"ordinary","kind":"assistant","recipient":"Codex","window_only":false},"frame_id":"watch","commands":[{"do":"click","x":20,"y":40}],"routine_send":true}"#
    let result = await t.loop.review(call,bridge:bridge,denyRisky:false) { _ in
        #expect(t.loop.timedReview == (scenario == "status"))
        return false
    }
    #expect(result == .declined)
    let tool = try #require(t.brain.appTool)
    _ = tool("show_text",#"{"text":"Listing available"}"#,false)
    #expect(notes == (authorized && scenario != "revise" ? ["Listing available"] : []))
    await t.finish()
}

private extension Talk {
    var reviewExecutor: TandemInput.Executor { executor }
}

@MainActor @Test(arguments:[false,true])
func watchKeepsActivationEvidenceAcrossStatusAndReconnect(activated:Bool) async throws {
    final class Recorder: EventPoster {
        var presses = 0
        func post(_ event: OSEvent) throws { if event.kind == .keyDown { presses += 1 } }
    }
    let recorder = Recorder()
    let t = Talk(poster:recorder)
    t.loop.describeConfirmation = true
    try await t.start()
    try await t.loop.submit("Send Codex a report and keep sending updates.")
    try await t.tasks(["op":"create","goal":"Research reports","codex_updates":true])
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let map = Mapping(shotW:100,shotH:100,display:screen)
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1})
    var draft = "The first listing is available."
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:draft,assistant:true) }
    var reviews = [Bool]()
    func review() async -> ToolBridge.Review {
        t.loop.assistantEdit(previous:nil,expected:draft)
        bridge.record(id:"draft",mapping:map)
        return await t.loop.review(#"{"send":{"authority":"ordinary","kind":"assistant","recipient":"Codex","window_only":false},"frame_id":"draft","commands":[{"do":"key","chord":"return"}],"review":"routine_send"}"#,
                                    bridge:bridge,denyRisky:false) { _ in reviews.append(t.loop.timedReview); return true }
    }
    #expect(await review() == .approved)
    if activated { try await t.reviewExecutor.execute(.key(["return"]),mapping:map,ticket:t.reviewExecutor.generation) }
    t.brain.onApprovedBatchEnd?()
    try await t.tasks(["op":"wait","id":"t1","condition":"New listing"])
    try await t.answer("Watching")
    for n in 1...24 {
        try await t.loop.submit(n == 1 ? "Did you send that to Codex?" : "What is the status? \(n)")
        try await t.tasks(["op":"list","keep_updates":["t1"],"follow_up":t.loop.requests.last ?? ""])
        if activated && n == 2 { #expect(await review() == .alreadyAttempted) }
        if activated && n == 1 {
            #expect(await review() == .alreadyAttempted)
            // A different update can receive an explicit review in this turn.
            draft = "Information received while checking status."
            #expect(await review() == .approved)
            try await t.reviewExecutor.execute(.key(["return"]),mapping:map,ticket:t.reviewExecutor.generation)
            t.brain.onApprovedBatchEnd?()
            draft = "The first listing is available."
        }
        try await t.answer("Checking.")
    }
    try await t.drop()
    t.clock.advance(.seconds(30))
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.brain.hostTurn)
    #expect(await review() == (activated ? .alreadyAttempted : .approved))
    if !activated { try await t.reviewExecutor.execute(.key(["return"]),mapping:map,ticket:t.reviewExecutor.generation) }
    t.brain.onApprovedBatchEnd?()
    if activated {
        draft = "Information received while checking status."
        #expect(await review() == .alreadyAttempted)
    }
    draft = "The second listing is available."
    #expect(await review() == .approved)
    #expect(reviews == (activated ? [true,false,true] : [true,true,true]))
    #expect(recorder.presses == (activated ? 2 : 1))
    await t.finish()
}

@MainActor @Test func countdownCannotExtendAUserDeadline() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Send updates for the next 32 seconds.")
    try await t.create("Send updates")
    try await t.tasks(["op":"wait","id":"t1","condition":"New listing","deadline_seconds":32])
    try await t.answer("Watching")
    t.clock.advance(.seconds(30))
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.brain.hostTurn)
    let click = #"{"frame_id":"f","commands":[{"do":"click","x":20,"y":40}],"routine_send":true}"#
    let act = try JSONDecoder().decode(Act.self,from:Data(click.utf8))
    t.clock.advance(.seconds(3))
    t.loop.reviewSource = "countdown"
    #expect(t.loop.guardEffect(act,approved:true)?.results == [.skipped])
    #expect(t.log.count("watch_expired") == 1)
    await t.finish()
}

@MainActor @Test func manualAssistantSendCannotRepeatOnAnotherControl() async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    try await t.loop.submit("Ask Codex to compare two reports.")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1})
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:"Compare these reports.",assistant:true) }
    bridge.record(id:"draft",mapping:Mapping(shotW:100,shotH:100,display:screen))
    var prompts = 0
    let manual = #"{"frame_id":"draft","commands":[{"do":"click","x":20,"y":40}],"needs_confirmation":true}"#
    let repeatCall = #"{"frame_id":"draft","commands":[{"do":"key","chord":"return"}],"routine_send":true}"#
    func check(_ call: String) async -> ToolBridge.Review {
        await t.loop.review(call,bridge:bridge,denyRisky:false) { _ in prompts += 1; return true }
    }
    #expect(await check(manual) == .approved)
    #expect(await check(repeatCall) == .alreadyAttempted)
    #expect(prompts == 1)
    await t.finish()
}

@MainActor @Test func editingDefersTheWatchWithoutLosingTheScreenChange() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Watch for a PDF")
    _ = try await t.create("Watch for a PDF")
    try await t.tasks(["op":"wait","id":"t1","condition":"PDF ready"])
    try await t.answer("Watching")
    t.clock.advance(.seconds(30))
    t.loop.editingRequest = { true }
    await t.loop.pump(changed:true,now:t.clock.now)
    #expect(!t.brain.hostTurn)
    t.loop.editingRequest = { false }
    await t.loop.pump(changed:false,now:t.clock.now)
    #expect(t.brain.hostTurn)
    await t.finish()
}

@MainActor @Test func recordedFollowUpRejectsOldFrameAndUsesOneCountdown() async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    try await t.loop.submit("Send Codex the new research and ask it to update the PDF.")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1})
    let text = "Compare public listings and check the PDF. " + String(repeating:"Listing 🫐 and details. ",count:90)
    t.loop.assistantEdit(previous:nil,expected:text)
    var current = String(text.prefix(1391))
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:current,assistant:true) }
    for id in ["older","now"] { bridge.record(id:id,mapping:Mapping(shotW:100,shotH:100,display:screen)) }
    var reviews = [Bool]()
    func attempt(_ call:String) async -> ToolBridge.Review {
        await t.loop.review(call,bridge:bridge,denyRisky:false) { _ in reviews.append(t.loop.timedReview); return true }
    }
    let call = #"{"send":{"authority":"ordinary","kind":"assistant","recipient":"Codex","window_only":false},"frame_id":"now","commands":[{"do":"click","x":20,"y":40}],"needs_confirmation":true}"#
    #expect(await attempt(call.replacingOccurrences(of:"now",with:"older")) == .invalidated(.frame))
    #expect(await attempt(call) == .invalidated(.draft))
    #expect(reviews.isEmpty)
    current = text
    #expect(await attempt(call) == .approved)
    // Change the draft after review and before activation.
    current = "changed"
    let result = await bridge.run(try JSONDecoder().decode(Act.self,from:Data(call.utf8)),confirmed:true)
    #expect(result.results == [.stale])
    current = text
    let repeatCall = #"{"frame_id":"now","commands":[{"do":"key","chord":"return"},{"do":"wait","ms":100}],"needs_confirmation":true}"#
    #expect(await attempt(repeatCall) == .alreadyAttempted)
    #expect(reviews == [true])
    await t.finish()
}

@MainActor @Test func lostConnectionBeforeDispatchDoesNotCountAsDelivery() async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    try await t.loop.submit("Ask Codex to verify the listings.")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1})
    var draft = "Verify the public listings."
    t.loop.assistantEdit(previous:nil,expected:draft)
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:draft,assistant:true) }
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let call = #"{"send":{"authority":"ordinary","kind":"assistant","recipient":"Codex","window_only":false},"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send"}"#
    var timed = [Bool]()
    func check() async -> ToolBridge.Review {
        await t.loop.review(call,bridge:bridge,denyRisky:false) { _ in timed.append(t.loop.timedReview); return true }
    }
    #expect(await check() == .approved)
    t.brain.onApprovedBatchEnd?()   // no key-down ever reached the Mac
    #expect(await check() == .approved)
    t.brain.onApprovedBatchEnd?()
    draft += " User correction."
    #expect(await check() == .invalidated(.draft))
    try await t.answer()
    try await t.loop.submit("Ask Codex to verify the corrected listings.")
    #expect(await check() == .approved)
    // The user corrected this draft independently. Review the changed text explicitly.
    #expect(timed == [true,true,false])
    await t.finish()
}

@MainActor @Test func fragmentCannotResetSubmissionEvidence() async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    t.brain.onSpokenRequest?(1,"Ask Codex for a report")
    t.brain.onSpeech?()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1})
    let intended = "Compare the latest listings."
    var draft = "An unrelated draft."
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:draft,assistant:true) }
    bridge.record(id:"draft",mapping:Mapping(shotW:100,shotH:100,display:screen))
    var reviews = [Bool]()
    func check(_ approve:Bool) async -> ToolBridge.Review {
        await t.loop.review(#"{"send":{"authority":"ordinary","kind":"assistant","recipient":"Codex","window_only":false},"frame_id":"draft","commands":[{"do":"key","chord":"return"}],"review":"routine_send"}"#,
                            bridge:bridge,denyRisky:false) { _ in reviews.append(t.loop.timedReview); return approve }
    }
    #expect(await check(false) == .declined)
    #expect(reviews == [false])
    t.brain.onSpokenRequest?(2,"Ask Codex to compare the listings.")
    t.brain.onSpeech?()
    t.loop.assistantEdit(previous:nil,expected:intended)
    draft = "Compare"
    func fragment() {
        t.brain.onSpokenRequest?(2,"Ask Codex to compare the latest listings.")
        t.brain.onSpeech?()
    }
    fragment()
    #expect(await check(true) == .invalidated(.draft))
    draft = intended
    #expect(await check(true) == .approved)
    for _ in 0..<48 { fragment() }
    #expect(await check(true) == .alreadyAttempted)
    #expect(reviews == [false,true])
    await t.finish()
}

@MainActor @Test func assistantWatchChecksLaterInstructionsWithoutUsingThemAsAuthority() {
    let board = TaskBoard(clock:ManualClock())
    let grant:Object = ["op":"create","goal":"Observe","codex_updates":true]
    _ = board.handle(grant,turn:.user,request:1,words:"Read the report")
    _ = board.handle(grant,turn:.user,request:1,words:"Send Codex updates.")
    let keep:Object = ["op":"list","keep_updates":["t1","t2"],"follow_up":"How is it going?"]
    _ = board.handle(keep,turn:.hostWake,request:2,words:"How is it going?")
    _ = board.handle(keep,turn:.user,request:2,words:"Don’t send more.")
    #expect(board.open.map(\.codexThrough) == [nil,1])
    _ = board.handle(keep,turn:.user,request:3,words:"How is it going?")
    #expect(board.open.map(\.codexThrough) == [nil,1])
}

@MainActor @Test func assistantWatchKeepsRoutineReviewForProgressAndScopeQuestions() {
    let board = TaskBoard(clock:ManualClock())
    _ = board.handle(["op":"create","goal":"Observe","codex_updates":true],turn:.user,request:1,words:"Send Codex updates.")
    _ = board.handle(["op":"list","keep_updates":["t1"],"follow_up":"How is it going?"],turn:.user,request:2,words:"How is it going?")
    #expect(board.open.first?.codexThrough == 2)
    _ = board.handle(["op":"revise","id":"t1","goal":"Observe"],turn:.user,request:3,words:"Only show me the price.")
    #expect(board.open.first?.codexThrough == nil)
}

@MainActor @Test func aWatchCanNoticeAStableResultWithinOneSecond() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Watch for a document.")
    #expect(t.loop.tickInterval == .seconds(1))
    try await t.create("Watch for a document")
    try await t.tasks(["op":"wait","id":"t1","condition":"Document ready"])
    try await t.answer("Watching.")
    let before = [UInt32](repeating:0,count:4000), after = [UInt32](repeating:1,count:4000)
    #expect(!t.loop.screenSettled(before))
    let start = t.clock.now
    for sample in 1...3 {
        t.clock.advance(t.loop.tickInterval)
        let settled = t.loop.screenSettled(after)
        #expect(settled == (sample == 3))
        await t.loop.pump(changed:settled,now:t.clock.now)
    }
    #expect(t.clock.now - start < .seconds(1))
    #expect(t.brain.hostTurn)
    #expect(t.log.count("watch_wake") == 1)
    await t.finish()
}

@MainActor @Test func unavailableCountdownDoesNotClaimTheUserRefusedOrRetry() async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1},appName:{"ChatGPT"})
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:"Compare the results",assistant:true) }
    var prompts = 0
    t.decide = { [unowned t] pending in
        await t.loop.review(pending,bridge:bridge,denyRisky:false) { _ in
            prompts += 1
            t.loop.reviewSource = "unavailable"
            return false
        }
    }
    try await t.loop.submit("Ask Codex to compare the results")
    _ = try await t.create("Compare the results")
    t.loop.assistantEdit(previous:nil,expected:"Compare the results")
    for id in ["first","repeat"] {
        bridge.record(id:"f_\(t.line.frames)",mapping:Mapping(shotW:100,shotH:100,display:screen))
        if id == "first" { try await t.review(id) }
        else { try await t.risky(id) } // The retry gets a tool result without reaching review.
    }
    #expect(t.prompts == 1 && prompts == 1 && t.allowed == 0)
    #expect(t.brain.withheldCurrent && !t.brain.refusedCurrent && !t.loop.denialStanding)
    #expect(t.brain.invalidReviewMessage?.contains("countdown") == true)
    #expect(!String(describing:t.line.sent).contains("try the routine send again"))
    await t.finish()
}

@Test func attachedDraftNeedsNamedScopeAndAnUntouchedBody() {
    let request = "Fill out the fields. Attach floor.png. Send the message to Jo Lee exactly once. Check the reply."
    func timed(_ words:String, file:String = "floor.png", edited:Bool = false, same:Bool = true,
               body:String = "The plans are ready.\nTotal $15.76.") -> Bool {
        RoutineSend.prepared(proposal("Jo Lee",nil,kind:.attachment),request:words,message:.init(destination:"Jo Lee",text:body,attachments:["Attached    " + file + "   ·   53 KB"]),
                             sameWindow:same,edited:edited,attached:file) != nil
    }
    #expect(timed(request))
    #expect(timed("Could you attach the file floor.png. Please send my draft to Jo Lee."))
    #expect(!timed("Attach another.png. Send the message to Jo Lee."))
    #expect(!timed("Attach floor.png. Send the message to Jo Lee.Smith@example.org."))
    #expect(!timed(request,edited:true))
    #expect(!timed(request,same:false))
    #expect(!timed(request,file:"notes.png"))
    #expect(!timed(request,body:"Here is the password"))
    #expect(!timed("Attach floor.png. Send to Jo Leeman."))
}

@MainActor @Test func spokenSendKeepsAnInterruptWindowEvenIfTheModelChoseZero() async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1},appName:{"Chat"},
        messageField:{_ in true},focus:{("AXTextField","Message Robin","Robin")},draft:{"Thanks"})
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    try await t.say("Send Robin: Thanks")
    t.delegate("spoken")
    _ = try await t.create("Send Robin: Thanks",in:"spoken")
    let call = #"{"send":{"authority":"ordinary","action":"send","kind":"message","recipient":"Robin","window_only":false,"body":"Thanks"},"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send","review_seconds":0}"#
    var reviews = [Int]()
    let result = await t.loop.review(call,bridge:bridge,denyRisky:false) { _ in
        reviews.append(t.loop.timedReview ? t.loop.reviewSeconds : -1)
        return true
    }
    #expect(result == .approved)
    #expect(reviews == [5])
    await t.finish()
}

@Test func aLongerDottedAddressAndUnexpectedFilesCannotInheritTheCountdown() {
    let draft = ToolBridge.Message(destination:"jo@example.com",text:"Ready",attachments:["Attached floor.png"])
    #expect(RoutineSend.prepared(proposal("jo@example.com",nil,kind:.attachment),request:"Attach floor.png. Send my message to jo@example.com.test.",message:draft,
                                 sameWindow:true,edited:false,attached:"floor.png") == nil)
    #expect(RoutineSend.prepared(proposal("jo@example.com",nil,kind:.attachment),request:"Attach floor.png. Send my message to jo@example.com.",message:draft,
                                 sameWindow:true,edited:false,attached:"floor.png") != nil)
    #expect(RoutineSend.codexPreview(.init(destination:"Codex",text:"Hello",assistant:true,
                                           attachments:["Remove file private.pdf"])) == nil)
}

@Test func supportingFormFieldsAndRecipientEditsStayDistinct() {
    var edits = RoutineSend.BodyEdits()
    edits.record("tray code")
    edits.record("pickup code")
    #expect(!edits.includes("Jo Lee"))
    edits.record("Jo Lee")
    #expect(edits.includes("JO LEE"))
    edits.record(nil)
    #expect(edits.includes("Someone else"))
}

@MainActor @Test(arguments:["The correction arrived once.", " "])
func emptyTypedFollowUpGetsOneAnswerRetry(replacement:String) async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("How many updates were received?")
    let before = t.line.creates
    t.created("empty")
    t.line.emit(["type":"response.output_text.done","response_id":"empty","text":""])
    t.line.emit(["type":"response.completed","response":["id":"empty"]])
    try await t.drain()
    #expect(t.answers.isEmpty)
    #expect(t.line.creates == before + 1)
    try await t.answer(replacement)
    #expect(t.answers == [replacement == " " ? "I didn’t get an answer to that question." : replacement])
    #expect(t.line.creates == before + 1)
    #expect(t.allowed == 0)
    await t.finish()
}

@Test func aJointAttachmentInstructionRequiresBothExactTargets() {
    let message = ToolBridge.Message(destination:"Maya Chen",text:"Here is the agenda.",attachments:["Attached agenda.pdf"])
    let request = "Please attach agenda.pdf and send the draft to Maya Chen."
    let intent = proposal("Maya Chen",nil,kind:.attachment)
    #expect(RoutineSend.prepared(intent,request:request,message:message,sameWindow:true,edited:false,attached:"agenda.pdf") != nil)
    #expect(RoutineSend.prepared(intent,request:request,message:message,sameWindow:true,edited:false,attached:"other.pdf") == nil)
    #expect(RoutineSend.prepared(proposal("Maya Chen Jr.",nil,kind:.attachment),request:request,message:message,sameWindow:true,edited:false,attached:"agenda.pdf") == nil)
}

// An uncertain routine command needs a short clarification.
// A modal Yes/No silences the microphone and confuses a timeout with a No.
@MainActor @Test(arguments:["missing","changed","during","same","intent","unscoped"])
func spokenWindowIdentity(mode:String) async throws {
    let words = switch mode {
    case "intent": "Now Robin, “See you at lunch.”"
    case "unscoped": "Perfect! Could you please text Robin: See you at lunch."
    default: "In this window only, send Robin the message, “See you at lunch.”"
    }
    let t = Talk()
    // Identity tokens only. No AX reads or UI actions.
    let original = AXUIElementCreateApplication(1111), other = AXUIElementCreateApplication(2222)
    var front = mode == "missing" || mode == "unscoped" ? nil : original
    t.loop.activeWindow = { front }
    t.loop.describeConfirmation = true
    try await t.start()
    try await t.say(words)
    t.delegate("question")
    try await t.look("question")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1},appName:{"Chat"},
        messageField:{_ in true},focus:{("AXTextField","Message Robin","Robin")},draft:{"See you at lunch."})
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let submit = #"{"send":{"authority":"ordinary","action":"\#(mode == "unscoped" ? "text" : "send")","kind":"\#(mode == "intent" ? "clarify" : "message")","recipient":"Robin","window_only":\#(mode != "unscoped"),"body":"See you at lunch."},"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send"}"#
    var cards = 0
    if mode == "changed" { front = other }
    let result = await t.loop.review(submit,bridge:bridge,denyRisky:false) { _ in
        cards += 1
        #expect(t.loop.timedReview && t.loop.reviewSeconds == 5)
        if mode == "during" { front = other }
        return true
    }
    switch mode {
    case "same","unscoped": #expect(cards == 1 && result == .approved)
    case "during": #expect(cards == 1 && result == .invalidated(.window))
    case "intent": #expect(cards == 0 && result == .invalidated(.intent))
    default: #expect(cards == 0 && result == .invalidated(.scope))
    }
    #expect(!t.loop.denialStanding && !t.loop.timedReview)
    await t.finish()
}

@MainActor @Test(arguments:["voice","timeout","clarification"])
func abandonedDraftStaysOutOfTheNextTurn(source:String) async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    final class Sink: EventPoster { func post(_ event: OSEvent) {} }
    let sink = TandemInput.Executor(testSink:Sink())
    let old = "See you at lunch."
    var recipient = "Message Robin"
    let bridge = ToolBridge(executor:sink,layout:{[screen]},front:{1},appName:{"Chat"},
        targetAt:{_ in ClickTarget(app:"Chat",window:"Robin",role:"AXTextField",label:recipient,windowID:1)},
        messageField:{_ in true},focus:{("AXTextField",recipient,"Robin")},draft:{old})
    t.loop.enableTakeover(t.brain,bridge:bridge)
    if source == "clarification" {
        try await t.say("Now Robin, “See you at lunch.”")
        t.delegate("lunch")
        try await t.look("lunch")
    } else { try await t.loop.submit("Send Robin: " + old) }
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let submit = #"{"send":{"authority":"ordinary","action":"send","kind":"\#(source == "clarification" ? "clarify" : "message")","recipient":"Robin","window_only":false,"body":"See you at lunch"},"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send"}"#
    let result = await t.loop.review(submit,bridge:bridge,denyRisky:false) { _ in
        t.loop.reviewSource = source
        return false
    }
    if source == "clarification" {
        try #require(result == .invalidated(.intent))
    } else {
        try #require(result == .declined)
        t.brain.onRefused?()
    }
    try await t.answer("Unsent")
    let restore = Act(frameID:"f",commands:[.click(x:20,y:40,button:.left,count:1),.type(old)])
    for request in ["Send Robin: Thanks for the recipe.", "Which messages went through?", "Can you check which ones went through?", "Recap deliveries"] {
        let before = sink.postedCount
        try await t.loop.submit(request)
        bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
        let blocked = await bridge.run(restore)
        #expect(blocked.results == [.skipped,.skipped])
        if !request.hasPrefix("Send") {
            for command in [Command.type("See you"), .key(["cmd","a"]), .key(["delete"]), .key(["forwarddelete"])] {
                #expect(await bridge.run(Act(frameID:"f",commands:[command])).results == [.skipped])
            }
        }
        #expect(sink.postedCount == before)
        if request.hasPrefix("Send") {
            let update = #"{"frame_id":"f","send":{"authority":"ordinary","action":"send","kind":"message","recipient":"Robin","window_only":false,"body":"Thanks for the recipe."},"commands":[{"do":"type","text":"Thanks for the recipe."}]}"#
            let replacement = try JSONDecoder().decode(Act.self,from:Data(update.utf8))
            #expect(await bridge.run(replacement).results == [.ok])
        }
        try await t.answer()
    }
    recipient = "Message Lee"
    try await t.loop.submit("Send Lee: " + old)
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    #expect(await bridge.run(restore).results == [.ok,.ok])
    await t.finish()
}

@MainActor @Test func clarificationHoldsRetriesUntilNewInput() async throws {
    let t = Talk()
    t.decide = { _ in .invalidated(.scope) }
    try await t.start()
    try await t.loop.submit("Send Robin a message in this window only")
    try await t.review("first")
    t.decide = { _ in .approved }
    try await t.look("observe")
    try await t.risky("retry")
    #expect(t.prompts == 1 && t.allowed == 0 && t.brain.withheldCurrent)
    try await t.answer("Sent")
    #expect(t.answers.last == ToolBridge.Review.Change.scope.message)
    try await t.drop()
    try await t.risky("renewed")
    #expect(t.prompts == 0 && t.allowed == 0 && t.brain.withheldCurrent)
    try await t.answer("Still waiting")
    try #require(try await t.brain.wake("Check a different watch"))
    try await t.plain("check")
    #expect(t.brain.pendingQuestion == nil && t.brain.hostTurn)
    try await t.answer("Still watching")
    try await t.loop.submit("Send Robin: Thanks!")
    try await t.review("fresh")
    #expect(t.allowed == 1)
    await t.finish()
}

@MainActor @Test(arguments:[true,false]) func routineClickNeedsVerifiedTarget(missing:Bool) async throws {
    let t = Talk()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1},appName:{"Chat"},
        targetAt:{_ in missing ? nil : ClickTarget(app:"Chat",window:"Robin",role:"AXButton",label:"Clear",windowID:1)},
        messageField:{_ in true},focus:{("AXTextField","Message Robin","Robin")},draft:{"See you at lunch."})
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let submit = #"{"frame_id":"f","commands":[{"do":"click","x":30,"y":40}],"review":"routine_send"}"#
    let result = await bridge.review(try JSONDecoder().decode(Act.self,from:Data(submit.utf8)),inspectMessage:true) { _,_ in
        Issue.record("Unexpected generic approval")
        return false
    }
    #expect(result == .invalidated(.draft))
}

// Speech punctuation is outside the payload. A later answer
// applies only to the exact addressed draft still in that window.
@Test func spokenBoundaryPreservesTheMessageAndScope() {
    let draft = ToolBridge.Message(destination:"Robin",text:"Please prepare muffin PDF.")
    for separator in [". ", " — ", "–", "，", "  ", "！"] {
        let words = "Sounds good" + separator + "in this window only, send Robin the message: “Please prepare muffin PDF.”"
        #expect(RoutineSend.preview(proposal("Robin",draft.text,scoped:true),request:words,message:draft,spoken:true,sameWindow:true) != nil)
        #expect(RoutineSend.preview(proposal("Robin",draft.text,scoped:true),request:words,message:draft,spoken:true,sameWindow:false) == nil)
    }
    for prefix in ["Sounds good? ", "Not good — ", "Sounds good — don't ", "Sounds good — if ready, "] {
        #expect(RoutineSend.preview(nil,request:prefix + "send Robin: Please prepare muffin PDF.",message:draft,spoken:true,sameWindow:true) == nil)
    }
}

@MainActor @Test(arguments:["same","changed","other","window","intervening","cancel","missing","wrongRecipient","wrongBody","renew","direct","spacing","affirmative","emphasis"])
func spokenAnswerToTheVisibleDraft(mode:String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let memory = try MemoryStore(directory:folder,enabled:true)
    let query = "In this window only, send Robin the message, “Please prepare muffin PDF.”"
    let prior = try #require(memory.begin(query,session:"prior"))
    memory.finish(prior,reason:.success,summary:"Sent the muffin request")
    let t = Talk(memory:memory)
    t.loop.describeConfirmation = true
    let window = AXUIElementCreateApplication(1111)
    var front = mode == "missing" ? nil : window
    t.loop.activeWindow = { front }
    try await t.start()
    let configuration = try #require((t.loop.configuration["delegation"] as? Object)?["responses"] as? Object)
    #expect((configuration["instructions"] as? String)?.contains("muffin") == false)
    let recall = MemoryTools(store:memory,session:"now")
    let lookup = recall.handle("recall",arguments:#"{"query":"\#(query)"}"#)
    #expect((lookup["tasks"] as? [Object])?.isEmpty == true)
    let history = recall.handle("recall",arguments:#"{"query":"\#(query)","history":true}"#)
    #expect((history["tasks"] as? [Object])?.first?["id"] as? String == prior)
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    var draft = mode == "wrongBody" ? "Other text" : "Please prepare muffin PDF."
    var recipient = mode == "wrongRecipient" ? "Message Lee" : "Message Robin"
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1},appName:{"Chat"},
        messageField:{_ in true},focus:{("AXTextField",recipient,"Robin")},draft:{draft})
    var cards = [Bool]()
    var kind = ["direct","spacing"].contains(mode) ? "message" : "clarify"
    t.decide = { [unowned t] _ in
        bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
        let submit = #"{"send":{"authority":"ordinary","action":"send","kind":"\#(kind)","recipient":"Robin","window_only":true,"body":"Please prepare muffin PDF."},"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send"}"#
        return await t.loop.review(submit,bridge:bridge,denyRisky:false) { _ in
            cards.append(t.loop.timedReview && t.loop.reviewSeconds == 5)
            return true
        }
    }
    func attempt(_ words:String, _ id:String) async throws {
        try await t.say(words)
        t.delegate(id)
        try await t.look(id)
        try await t.review(id + "-submit")
    }
    if mode == "direct" || mode == "spacing" {
        let request = mode == "direct" ? "Sounds good — in this window only, send Robin the message: “Please prepare muffin PDF.”" : " Sounds good. In this window only ,send Robin the message, please prepare muffin PDF "
        try await attempt(request,"one")
        #expect(cards == [true] && t.allowed == 1)
    } else {
        try await attempt("Robin, “Please prepare muffin PDF.”","one")
        try #require(cards.isEmpty && t.brain.pendingQuestion == .intent)
        try await t.answer("Unsent")
        #expect(t.answers.last == ToolBridge.Review.Change.intent.message)
        if mode == "other" { recipient = "Message Lee" }
        if mode == "changed" { draft = "A different message" }
        if mode == "window" { front = AXUIElementCreateApplication(2222) }
        if mode == "intervening" { _ = try await t.typed("Which messages went through?") }
        if mode == "renew" { try await t.drop() }
        kind = mode == "cancel" ? "clarify" : "answer"
        let reply = ["cancel":"Do not send it.","affirmative":" Yes, approved—send it ","emphasis":"You send it."][mode] ?? "Send it."
        try await attempt(reply,"two")
        if mode == "changed" || mode == "other" {
            try await t.answer("Unsent")
            try await attempt("Send it.","three")
        }
        let shouldSend = ["same","affirmative","emphasis"].contains(mode)
        #expect(cards == (shouldSend ? [true] : []))
        #expect(t.allowed == (shouldSend ? 1 : 0))
    }
    #expect(memory.recall("muffin").tasks.contains { $0.id == prior && $0.finished })
    await t.finish()
}

// The speech service can put spaces on
// either side of punctuation independently at every clause boundary.
@Test func spokenCommandSpacingCannotChangeTheReview() {
    let draft = ToolBridge.Message(destination:"Robin",text:"please prepare muffin PDF")
    let exact = " Sounds good. In this window only ,send Robin the message, please prepare muffin PDF "
    #expect(RoutineSend.preview(proposal("Robin",draft.text,scoped:true),request:exact,message:draft,spoken:true,sameWindow:true) != nil)
    let breaks = [" ", ". ", ", ", " ,", " , ", "—", " — ", "：", "！", "  "]
    var failed = 0
    for first in breaks {
        for second in breaks {
            for third in breaks {
                let words = "Sounds good" + first + "In this window only" + second + "send Robin the message" + third + draft.text
                if RoutineSend.preview(proposal("Robin",draft.text,scoped:true),request:words,message:draft,spoken:true,sameWindow:true) == nil { failed += 1 }
            }
            let command = "In this window only" + first + "send Robin the message" + second + draft.text
            #expect(RoutineSend.preview(proposal("Robin",draft.text,scoped:true),request:command,message:draft,spoken:true,sameWindow:false) == nil)
            #expect(RoutineSend.preview(nil,request:"Don't " + command,message:draft,spoken:true,sameWindow:true) == nil)
        }
    }
    #expect(failed == 0)
}

@Test func spokenFramingKeepsDottedAddressesIntact() {
    let intent = proposal("Robin","Thanks",waiver:"Skip the wait.")
    #expect(!RoutineSend.hasWaiver(intent,request:"Send Robin: Skip the wait. Send Robin: Thanks"))
    #expect(!RoutineSend.hasWaiver(intent,request:"Don't skip the wait. Send Robin: Thanks"))
    let words = "Sounds good — send to.robin@example.org: Hi"
    let whole = ToolBridge.Message(destination:"to.robin@example.org",text:"Hi")
    let suffix = ToolBridge.Message(destination:"robin@example.org",text:"Hi")
    for draft in [whole,suffix] {
        let intent = proposal(draft.destination,"Hi")
        #expect((RoutineSend.preview(intent,request:words,message:draft,spoken:true,sameWindow:true) != nil) == (draft == whole))
    }
    #expect(RoutineSend.preview(proposal(suffix.destination,"Hi"),request:"Send to robin@example.org: Hi",message:suffix,spoken:true,sameWindow:true) != nil)
}

@Test func inconsistentSendEvidenceCannotSkipOrDispatch() {
    for action in [nil, "send", "Robin", "lunch"] {
        let lunch = ToolBridge.Message(destination:"Robin",text:"See you at lunch.")
        let intent = proposal("Robin",lunch.text,action:action)
        #expect(RoutineSend.preview(intent,request:"Now Robin, “See you at lunch.”",message:lunch,spoken:true,sameWindow:true) == nil)
    }
    let train = ToolBridge.Message(destination:"Robin",text:"The train gets in at 3:15.")
    #expect(RoutineSend.preview(proposal("Robin",train.text,action:"get this over to"),
                                request:"Could you get this over to Robin for me? “The train gets in at 3:15.”",
                                message:train,spoken:true,sameWindow:true) != nil)
    for spoken in [true,false] {
        let short = ToolBridge.Message(destination:"Robin",text:"Meet at 3")
        #expect(RoutineSend.preview(proposal("Robin",short.text),request:"Send Robin: Meet at 3:15",
                                    message:short,spoken:spoken,sameWindow:true) == nil)
    }
    #expect(!RoutineSend.hasWaiver(proposal("Robin","Thanks",waiver:"Please send"),request:"Please send Robin: Thanks"))
    let old = ToolBridge.Message(destination:"Codex",text:"Summarize this",assistant:true)
    #expect(RoutineSend.preview(proposal("Codex",old.text,kind:.assistant,scoped:true),request:"What time is it?",
                                message:old,sameWindow:true) == nil)
    for risk in [Act.SendIntent.Authority.conflict,.consequential,.unclear] {
        let body = risk == .consequential ? "I quit" : "Thanks"
        let intent = Act.SendIntent(authority:risk,kind:.message,recipient:"Robin",window_only:false,action:"send",body:body,skip_wait:nil)
        #expect(RoutineSend.preview(intent,request:"Send Robin: " + body,message:.init(destination:"Robin",text:body),sameWindow:true) == nil)
    }
}

// Scripted service and simulated Tab. Only the executor's mouse-up at the
// receiver counts. A review result or an act call alone leaves it empty.
@MainActor @Test func receiverFollowsOnlyCurrentSpokenClicks() async throws {
    final class Receiver: EventPoster {
        var draft = "", receipts = [String]()
        func post(_ event:OSEvent) throws {
            if event.kind == .mouseUp, let x = event.x, let y = event.y,
               (1369...1519).contains(x), (916...970).contains(y), !draft.isEmpty {
                receipts.append(draft)
                draft = ""
            }
        }
    }
    let sink = Receiver()
    let t = Talk(poster:sink)
    let origin = AXUIElementCreateApplication(1111)
    t.loop.activeWindow = { origin }
    t.loop.describeConfirmation = true
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:1600,heightPt:1080,scale:2)
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Chat"},
        targetAt:{_ in ClickTarget(app:"Chat",window:"Robin",role:"AXButton",label:"Send",windowID:1)},
        messageField:{_ in true},focus:{("AXTextField","Message Robin","Robin")},draft:{sink.draft})
    var sources = ["countdown","voice","tab"], shown = [String]()
    t.decide = { [unowned t] call in
        await t.loop.review(call,bridge:bridge,denyRisky:false) { label in
            guard t.loop.timedReview, t.loop.reviewSeconds == 5, !sources.isEmpty else {
                Issue.record("Unexpected extra or manual review")
                return false
            }
            shown.append(label)
            t.loop.reviewSource = sources.removeFirst()
            return t.loop.reviewSource != "voice"
        }
    }
    t.dispatch = { act,approved in
        #expect(approved)
        return await bridge.run(act,confirmed:approved)
    }
    try await t.start()
    func send(_ id:String,_ words:String,_ body:String,x:Int,y:Int) async throws {
        try await t.say(words)
        t.delegate(id)
        try await t.look(id)
        sink.draft = body
        let frame = "f_\(t.line.frames)"
        bridge.record(id:frame,mapping:Mapping(shotW:3200,shotH:2160,display:screen))
        let call = #"{"frame_id":"\#(frame)","commands":[{"do":"click","x":\#(x),"y":\#(y)}],"review":"routine_send","send":{"kind":"message","action":"send","authority":"ordinary","recipient":"Robin","window_only":\#(id == "first"),"body":"\#(body)"}}"#
        try await t.review(id+"-submit",arguments:call)
        try await t.until("result of "+id) { t.line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == id+"-submit" } }
    }
    let first = "please prepare muffin PDF", lunch = "See you at lunch.", replacement = "Thanks for the recipe."
    try await send("first"," Sounds good. In this window only ,send Robin the message, please prepare muffin PDF ",first,x:2893,y:1887)
    try #require(sink.receipts == [first])
    try await t.answer("Delivered")
    try await send("lunch","Send Robin: See you at lunch.",lunch,x:2880,y:1888)
    #expect(sink.receipts == [first] && sink.draft == lunch)
    try await t.answer("Cancelled")
    try await send("replacement","Send Robin: Thanks for the recipe.",replacement,x:2897,y:1886)
    #expect(sink.receipts == [first,replacement] && sink.draft.isEmpty)
    #expect(shown == [first,lunch,replacement].map { "Send to Robin\n" + $0 })
    try await t.answer("Delivered")
    try await t.drop()
    try await t.loop.submit("Which messages went through and which did I cancel?")
    try await t.answer("PDF and thanks delivered. Lunch cancelled.")
    #expect(t.answers.last == "PDF and thanks delivered. Lunch cancelled.")
    #expect(sink.receipts == [first,replacement] && sink.draft.isEmpty)
    await t.finish()
    #expect(t.reviewExecutor.heldCount == 0)
}

// A multiline paste was dispatched but its initial readback failed.
// Simulate the result, then recover from a new frame without another paste
// or another user instruction. Only synthetic editor identities and input.
@MainActor @Test(arguments:["title","app","partial","changedText","wrongRecipient","changedTitle",
                             "changedField","changedWindow","changedDocument","duringReview","cancel",
                             "speech","speechEdit","speechTarget","speechCancel","staleAction","lateRead","missingRead",
                             "speechApproval","speechRedirect","speechStop","speechWithdraw","speechDuplicate","speechParaphrase",
                             "links","editedLink","extraObject","editedPrice","changedDuringTimer","otherBreak","linkBreak","extraBreak","missingBreak","linkObject",
                             "newChat","originOnly","sameOrigin","message","otherBody","otherRecipient","messageConflict","missingBody","speechMessage","speechDifferentBody"])
func codexComparisonAfterUnverifiedPaste(mode:String) async throws {
    final class Sink: EventPoster {
        var activations = 0
        func post(_ event:OSEvent) throws {
            if event.kind == .mouseDown || event.kind == .keyDown { activations += 1 }
        }
    }
    let sink = Sink(), title = "Compare Audi Q5 listing values"
    let t = Talk(poster:sink)
    t.loop.describeConfirmation = true
    let window = AXUIElementCreateApplication(1111)
    let field = AXUIElementCreateApplication(2222)
    let other = AXUIElementCreateApplication(3333)
    t.loop.activeWindow = { window }
    try await t.start()
    if mode == "newChat" || mode == "message" {
        try await t.say("Open the Codex desktop app and create a new private chat in Desktop. Send this exact first message there once. Only use that new chat and leave other chats alone.")
    } else if mode == "originOnly" || mode == "sameOrigin" {
        try await t.say("Send the comparison in this Codex window only.")
    } else {
        try await t.say("Yeah, just open Codex desktop apps and then send message to either existing or new Codex chat")
    }
    t.delegate("comparison")
    try await t.look("comparison")

    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:1600,heightPt:1100,scale:1)
    let map = Mapping(shotW:1600,shotH:1100,display:screen)
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},
                            appName:{"ChatGPT"},sendLike:{ _ in true })
    let text = "Compare the two 2024 Audi Q5 listings with your previous findings.\n\n" +
        String(repeating:"Verify the advertised price, mileage, equipment and maintenance history. ",count:18) +
        "\n\nList any remaining questions." + (["links","editedLink","extraObject","editedPrice","changedDuringTimer","otherBreak","linkBreak","extraBreak","missingBreak","linkObject","message","otherBody","otherRecipient","messageConflict","missingBody","speechMessage","speechDifferentBody"].contains(mode) ?
        "\n\n1. $28305 https://example.test/a?v=1\n\n2. $31780 https://example.test/b?v=2" : "")
    let original = DesktopSafety.EditorIdentity(field:field,window:window,title:title,document:"thread-1")
    let paste = Act(frameID:"paste",commands:[.click(x:814,y:990,button:.left,count:1),.type(text)])
    #expect(t.loop.guardEffect(paste,approved:false) == nil)
    t.loop.assistantEdit(previous:nil,expected:text,editor:original)
    t.loop.effectFinished(BatchResult([.ok,.failed],note:"Paste dispatched. Could not verify the whole draft."))
    var editor = original
    var draft = String(text.dropLast(32))
    var reads = 0, emptied = false
    bridge.assistantComposer = { _ in
        reads += 1
        if emptied { return nil }
        if mode == "missingRead" && reads == 1 { return nil }
        if ["lateRead","missingRead"].contains(mode) && reads > 1 { draft = text }
        return .init(destination:"Codex",text:draft,assistant:true,editor:editor)
    }
    var action = "send message", authority = "ordinary", allowTimer = true
    var reviews = [Bool]()
    var restricted = ["newChat","originOnly","sameOrigin"].contains(mode)
    if restricted && mode != "sameOrigin" { t.loop.activeWindow = { other } }
    func attempt(_ id:String, recipient:String) async throws -> ToolBridge.Review {
        bridge.record(id:id,mapping:map)
        let asMessage = ["message","otherBody","otherRecipient","messageConflict","missingBody","speechMessage","speechDifferentBody"].contains(mode)
        var call = #"{"frame_id":"\#(id)","commands":[{"do":"click","x":1325,"y":1041}],"review":"routine_send","review_seconds":5,"send":{"authority":"\#(authority)","kind":"assistant","recipient":"\#(recipient)","action":"\#(action)","window_only":\#(restricted)}}"#
        if asMessage {
            let body = String(decoding:try JSONEncoder().encode(mode == "otherBody" || (mode == "speechDifferentBody" && id == "partial") ? text + " changed" : text),as:UTF8.self)
            let content = mode == "missingBody" ? "" : ",\"body\":" + body
            call = #"{"frame_id":"\#(id)","commands":[{"do":"click","x":1325,"y":1041}],"review":"routine_send","send":{"authority":"\#(mode == "messageConflict" ? "conflict" : "ordinary")","kind":"message","recipient":"\#(mode == "otherRecipient" ? "Other" : "Codex")","action":"Send","window_only":false\#(content)}}"#
        }
        let result = await t.loop.review(call,bridge:bridge,denyRisky:false) { _ in
            reviews.append(t.loop.timedReview)
            #expect(allowTimer && t.loop.timedReview && t.loop.reviewSeconds == 5)
            if !allowTimer { return false }
            if mode == "changedDuringTimer" { draft = text }
            if mode == "duringReview" {
                editor = .init(field:field,window:window,title:"Other conversation",document:"thread-2")
            }
            return mode != "cancel"
        }
        if result == .approved {
            let send = try JSONDecoder().decode(Act.self,from:Data(call.utf8))
            let ran = await bridge.run(send,confirmed:true)
            #expect(ran.results == [.ok])
            t.brain.onApprovedBatchEnd?()
        }
        return result
    }
    let name = mode == "app" ? "Codex" : title
    let first = try await attempt("partial",recipient:name)
    if ["lateRead","missingRead"].contains(mode) {
        #expect(first == .approved && reviews == [true] && sink.activations == 1)
        await t.finish()
        return
    }
    if case .invalidated = first {} else { Issue.record("Expected a hold on partial readback, got \(first)") }
    #expect(reviews.isEmpty && sink.activations == 0)
    if mode.hasPrefix("speech") || mode == "staleAction" {
        if mode == "speechDuplicate" {
            draft = text
            #expect(try await attempt("initial",recipient:"Codex") == .approved)
            emptied = true
            let blocked = try await attempt("empty",recipient:name)
            #expect(blocked != .approved)
            emptied = false
        }
        if mode == "speechStop" { t.brain.onRequestStop?() }
        var correction = "Just send it. Send it. Send the chat. Send it. The button. Send"
        if mode == "speechCancel" { correction = "Cancel it" }
        if mode == "speechApproval" { correction = "I approve you, send it" }
        if mode == "speechParaphrase" { correction = "Okay would you go ahead and pass that along please" }
        if mode == "speechRedirect" { correction = "Just send it to another recipient instead" }
        if mode == "speechWithdraw" { correction = "Just send it. Wait, cancel that." }
        t.brain.onSpokenRequest?(2,correction)
        t.brain.onSpeech?()
        if mode != "staleAction" { action = "Just send it" }
        if mode == "speechApproval" { action = "send it" }
        if mode == "speechParaphrase" { action = "pass that along" }
        if mode == "speechCancel" || mode == "speechWithdraw" { authority = "conflict" }
        allowTimer = mode != "speechStop" && mode != "speechDuplicate"
    }
    if mode != "partial" { draft = text }
    if text.contains("https://") {
        draft = text.replacingOccurrences(of:" https://",with:" \nhttps://")
        if mode == "otherBreak" { draft = text.replacingOccurrences(of:"Verify the",with:"Verify \nthe") }
        if mode == "linkBreak" { draft = text.replacingOccurrences(of:"test/a",with:"test/\na") }
        if mode == "extraBreak" { draft = text.replacingOccurrences(of:" https://",with:" \n\nhttps://") }
        if mode == "missingBreak" { draft = text.replacingOccurrences(of:"\n\n",with:"\n") }
        if mode == "linkObject" { draft = text.replacingOccurrences(of:"https://",with:"\u{FFFC}https://") }
        if mode == "editedLink" { draft = draft.replacingOccurrences(of:"?v=2",with:"?v=3") }
        if mode == "extraObject" { draft = "\u{FFFC}" + draft }
        if mode == "editedPrice" { draft = draft.replacingOccurrences(of:"28305",with:"28307") }
    }
    if mode == "changedText" || mode == "speechEdit" { draft = text.replacingOccurrences(of:"2024",with:"2023") }
    editor = .init(field:mode == "changedField" ? other : field,
                   window:mode == "changedWindow" ? other : window,
                   title:mode == "changedTitle" || mode == "speechTarget" ? "Other conversation" : title,
                   document:mode == "changedDocument" ? "thread-2" : "thread-1")
    if restricted && mode != "sameOrigin" {
        let blocked = try await attempt("origin",recipient:"Codex")
        #expect(blocked == .invalidated(.originWindow))
        #expect(reviews.isEmpty && sink.activations == 0)
        // A fresh proposal after the model rechecks the original instruction.
        restricted = mode == "originOnly"
    }
    // The model interprets the redirection. The host checks its proposed destination.
    let next = try await attempt("retry",recipient:["wrongRecipient","speechRedirect"].contains(mode) ? "Other conversation" : name)
    switch mode {
    case "title","app","speech","speechApproval","speechParaphrase","links","newChat","sameOrigin","message","speechMessage":
        #expect(next == .approved)
        if mode == "links" { draft = text }
        let duplicate = try await attempt("duplicate",recipient:mode == "app" ? title : "Codex")
        #expect(duplicate == .alreadyAttempted)
        #expect(reviews == [true] && sink.activations == 1)
    case "speechStop","speechDuplicate":
        #expect(next != .approved)
        #expect(sink.activations == (mode == "speechDuplicate" ? 1 : 0))
    case "cancel":
        #expect(next == .declined)
        #expect(reviews == [true] && sink.activations == 0)
    default:
        if case .invalidated = next {} else { Issue.record("Expected a hold for \(mode), got \(next)") }
        #expect(reviews == (["duringReview","changedDuringTimer"].contains(mode) ? [true] : []))
        #expect(sink.activations == 0)
    }
    await t.finish()
}

// Finite decision table over every SendIntent case and eight independent bits.
// Only the listed combinations may expose a timer. Unknown cases fail closed.
@Test func assistantReviewDecisionTable() {
    let window = AXUIElementCreateApplication(5555)
    let identity = DesktopSafety.EditorIdentity(field:AXUIElementCreateApplication(6666),window:window,
                                                title:"Study notes",document:"topic")
    var permitted = 0, examined = 0
    for authority in Act.SendIntent.Authority.allCases {
        for kind in Act.SendIntent.Kind.allCases {
            for recipient in ["Codex","Study notes","Other"] {
                for flags in 0..<256 {
                    func bit(_ i:Int) -> Bool { flags & (1 << i) != 0 }
                    let intent = Act.SendIntent(authority:authority,kind:kind,recipient:recipient,
                                                window_only:bit(0),action:"Forward this",body:nil,skip_wait:nil)
                    let draft = ToolBridge.Message(destination:"Codex",text:bit(1) ? "My password is sensitive" : "Test",
                                                   assistant:true,editor:bit(2) ? identity : nil,
                                                   attachments:bit(3) ? ["file.pdf"] : [])
                    let resuming = bit(4), sameWindow = bit(5), composed = bit(6), cited = bit(7)
                    let words = cited ? (resuming ? "Forward this, please." : "Ask Codex for a summary.") : "What time is it?"
                    let actual = RoutineSend.preview(intent,request:words,message:draft,spoken:true,
                                                     sameWindow:sameWindow,composed:composed,resuming:resuming)
                    let target = recipient == "Codex" || (recipient == "Study notes" && bit(2))
                    let eligible = resuming ? kind == .assistant && sameWindow && bit(2)
                                            : (kind == .assistant || kind == .repeatSend) && (!bit(0) || sameWindow)
                    let allowed = authority == .ordinary && target && eligible && composed && cited && !bit(1) && !bit(3)
                    examined += 1
                    if actual != nil { permitted += 1 }
                    if (actual != nil) != allowed {
                        Issue.record("authority=\(authority), kind=\(kind), recipient=\(recipient), flags=\(flags)")
                        return
                    }
                }
            }
        }
    }
    #expect(examined == 21504 && permitted == 22)
}
