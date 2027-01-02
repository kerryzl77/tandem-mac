import ApplicationServices
import ClockSupport
import CoreGraphics
import Foundation
import Testing
@testable import TandemCapture
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemMemory
@testable import TandemSession

// Which user request does a task come from? These tests run the product's loop, brain, task
// list, reconnect loop and callbacks over a scripted service. Nothing reaches the desktop.

@MainActor final class Line: Brain, SessionLog, EventPoster {
    // Historical packet replay.
    var legacyActions = true
    let (events, stream) = AsyncStream<Data>.makeStream()
    var sent = [Object](), rows = [Object](), frames = 0
    var executed = [Act]()
    func connect(key: String) async throws {}
    func send(_ event: Object) throws { sent.append(event); if event["type"] as? String == "response.create" { owed += 1 } }
    // The service begins a response for a response.create, or for words it announced a delegation for. A driver that
    // begins one for neither does the product's work, so a lost request passes. `owed` counts the open creates.
    private(set) var owed = 0
    private var words = false, announced = [String:Bool]()
    private(set) var unasked = [String]()
    private func follow(_ event: Object) {
        let named = (event["response"] as? Object ?? event["delegation"] as? Object)
        switch event["type"] as? String {
        case "session.input_transcript.delta": words = true
        case "session.delegation.created":
            guard let id = named?["response_id"] as? String, announced[id] == nil else { return }
            announced[id] = words || owed == 0         // Else it announces the response to the open create.
            words = false
        case "response.created":
            guard let id = named?["id"] as? String else { return }
            if announced[id] == true { announced[id] = false } else if owed > 0 { owed -= 1 } else { unasked.append(id) }
        default: break
        }
    }
    func close() { stream.finish() }
    func write(_ direction: String, _ event: Object) { rows.append(event) }
    // The product's own pattern, from EventLog.safe.
    func safe(_ text: String) -> String {
        text.replacingOccurrences(of:#"sk-[\w*-]{8,}"#,with:"[redacted]",options:.regularExpression)
    }
    func post(_ event: OSEvent) throws { Issue.record("Unexpected desktop input") }
    func emit(_ event: Object) { follow(event); stream.yield(try! JSONSerialization.data(withJSONObject:event)) }
    func count(_ type: String) -> Int { rows.filter { $0["type"] as? String == type }.count }
    var creates: Int { sent.filter { $0["type"] as? String == "response.create" }.count }
    // What went out as the user's own message, apart from screenshots.
    var messages: [String] {
        sent.compactMap { ($0["item"] as? Object)?["content"] as? [Object] }.flatMap { $0 }.compactMap { $0["text"] as? String }
            .filter { !$0.hasPrefix("{") }
    }
}

@MainActor final class Talk {
    let clock = ManualClock(), log = Line(), loop: Loop
    var lines = [Line](), brains = [LiveBrain](), seeds = [[String]](), answers = [String]()
    var dispatch: ((Act,Bool) async -> BatchResult)?
    var decide: ((String) async -> ToolBridge.Review)?
    var allow = false
    var settle: () async throws -> Bool = { true }
    // The product's own capture and input path, for tests that need them.
    var shoot: (() throws -> LiveBrain.Snapshot)?, wired: ((LiveBrain) -> Void)?, bridge: ToolBridge?
    private(set) var failure: Error?
    private let executor: TandemInput.Executor
    private var session: Task<String, Error>?
    private var responses = 0
    fileprivate var marks = 0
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
                let live = LiveBrain(transport:line,log:line,settle:{ [unowned self] in try await settle() },capture:{ [unowned self] in
                    line.frames += 1
                    if let shoot { return try shoot() }
                    return (Frame(id:"f_\(line.frames)",bounds:CGRect(x:0,y:0,width:100,height:100),width:100,height:100),Data([0]),line.frames)
                },execute:{ [unowned self] act,approved in
                    line.executed.append(act)
                    if let dispatch { return await dispatch(act,approved) }
                    return BatchResult([.ok])
                },review:{ [unowned self] pending in await decide?(pending) ?? (allow ? .approved : .declined) })
                live.clock = clock
                wired?(live)
                loop.attachTasks(live)
                loop.attachRequests(live)
                live.seed = seed ?? []
                seeds.append(seed ?? [])
                lines.append(line)
                brains.append(live)
                defer { live.close() }
                if seed != nil { loop.restore(live) }
                return try await live.run { [unowned self] in
                    loop.enableTakeover(live,bridge:bridge ?? ToolBridge(executor:executor))
                    if seed != nil { loop.reconnected() }
                }
            }
        }
        Task { [unowned self] in if case .failure(let error) = await session!.result { failure = error } }
        try await opened(1)
    }
    private func opened(_ count: Int, owed: Bool = false) async throws {
        try await until("connection \(count)") { lines.count == count }
        line.emit(["type":"session.started"])
        // At rest, or it has already asked about a request that was open at the loss.
        try await until("first frame") { line.frames == 1 && (owed || brain.idle || line.creates > 0) }
    }
    // Owed: words said just before the loss are still waiting for the new connection.
    func drop(owed: Bool = false) async throws {
        let count = lines.count
        line.close()
        try await until("gap") { log.count("connection_ended") == count }
        clock.advance(.seconds(count))      // The waits are 1 and then 2 seconds.
        try await opened(count + 1,owed:owed)
    }
    func finish() async { loop.stop(); line.close(); _ = try? await session?.value }
    // Responses the driver began although nobody asked for them, with the number of their connection.
    var unasked: [String] { lines.enumerated().flatMap { n,line in line.unasked.map { "\(n + 1):" + $0 } } }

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
@MainActor @Test(arguments:["answer","reminder","interruption","correction","stop","silent"],[false,true])
func discardedSpeechRepliesRecoverDesktopWork(path: String, allClicks:Bool) async throws {
    let t = Talk()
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

    // The user takes the mouse just after speaking.
    try await t.say("Is it a rental")
    try t.brain.pause(reason:"user_input")
    t.brain.resume()
    try await advance(2)
    try await t.say(" You can search by")
    t.created("search"); try await t.drain()
    try await t.say(" VIN, right")
    try await tool("search",frame:"f_\(l.frames)")
    // The extra words end nothing. The response goes on and its call runs once.
    #expect(l.executed.count == 1)
    try await advance(2)
    for i in 1...16 {
        t.created("search_\(i)")
        // Preserve all sixteen proposals in the original click-only trace.
        // In the paired trace four scrolls leave all sixteen calls executable.
        let scroll = !allClicks && i.isMultiple(of:4)
        try await tool("search_\(i)",frame:"f_\(l.frames)",
                       command:scroll ? #"{"do":"scroll","x":6,"y":5,"dy":80}"# : nil)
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
        // The user takes the mouse. Once input is quiet, the app looks again.
        try t.brain.pause(reason:"user_input")
        t.brain.resume()
        try await t.brain.reassess()
    }
    try await t.say(" new Codex desktop chat")
    try await end("split")
    try await t.say(" and compare it with the previous Q5")
    try await t.voice("I will set it up")
    try await advance(2)
    try await t.voice(" with the comparison request")
    t.delegate("late"); t.created("late"); try await t.drain()
    // Spoken words do not age a picture, so this call names one that was never sent.
    try await tool("late",frame:"f_0")
    t.created("one"); try await tool("one")
    try await advance(3)
    t.created("two"); try await tool("two")

    #expect(prior == 17)
    #expect(!l.rows.contains { $0["type"] as? String == "request_stalled" })
    #expect(l.executed.count == prior)
    #expect(l.rows.contains { $0["type"] as? String == "stale_frame" })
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
    } else {
        // With the previous answer complete, the second look can already
        // serve this request. It returned a frame and asked for the next step.
        #expect(l.creates == creates && l.frames == frames)
        #expect(l.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == "call_two" })
        #expect(!t.brain.speechPending)
    }
    if path == "silent" {
        try await advance(20)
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
            // The stale result and both rechecks still have unclaimed slots. Their late replies
            // name a picture that was never current here, so none acts. Each call is answered.
            for id in ["old-result","old-retry","old-repeat"] {
                t.created(id)
                try await tool(id,frame:"f_1")
                #expect(l.executed.count == prior)
            }
            // No response was dropped, so nothing has to be asked again.
            let requested = l.creates
            try await advance(3)
            #expect(l.creates == requested)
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
        // Words during a running call end nothing. The call is finished and answered.
        var held = true
        t.settle = { try await t.until("release") { !held }; return true }
        t.created("b")
        t.line.emit(["type":"response.output_item.done","response_id":"b",
                     "item":["type":"function_call","name":"look","arguments":"{}","call_id":"look"]])
        try await t.drain()
        try await t.say("Make it")
        #expect(t.line.count("interrupted_call") == 0)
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

// Live can delegate after the app forwarded the earlier speech
// and the caller has already started a new request. The service does not
// identify which set of words an unmatched delegation is answering.
@MainActor @Test(arguments:["hear","wait","other","same","sequential","inspect","recheck","silent"])
func spokenHandoffMemoryOwner(route: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-numbers-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), t = Talk(memory:store)
    let prior = try #require(store.begin("Find a cafe",session:"earlier"))
    store.finish(prior,reason:.success,summary:"Maple Street")
    let first = route == "hear" ? "Hey Tan, can you hear me" : route == "other" ? "Check my audio" : "One minute"
    let reply = route == "hear" ? "Yes, I can hear you." : route == "other" ? "Loud and clear." : "Okay, I’ll wait."
    let second = route == "hear" ? "Could you open" : route == "other" ? "Which city" : "What memory"
    let tail = route == "hear" ? " the Chrome browser and search ... Um" : route == "other" ? " am I in?" : " do you have for me"
    try await t.start()
    try await t.say(first)
    if route == "recheck" { t.settle = { false } }
    try await t.voice("Sure.")
    t.clock.advance(.seconds(4))
    try await t.until("quiet handoff") { t.line.creates == 1 }
    #expect(t.line.messages.last?.hasSuffix(first) == true)
    let overlaps = route != "same" && route != "sequential"
    if overlaps { try await t.say(second) }
    t.delegate("first")
    t.created("first")
    if overlaps { try await t.say(tail) }
    let continuation = route == "inspect"
    if continuation {
        t.line.emit(["type":"response.output_item.done","response_id":"first",
                     "item":["type":"function_call","name":"look","arguments":"{}","call_id":"inspect"]])
        t.line.emit(["type":"response.completed","response":["id":"first"]])
        try await t.until("continuation") { t.line.creates == 2 }
        try await t.drain()
        #expect(t.answers.isEmpty && store.tasks.count == 1)
        #expect(t.line.count("completion_rejected") == 0)
        t.settle = { true }
        // The service still owes a response for the initial quiet handoff.
        // Retire that older create before the continuation arrives.
        t.created("old")
        t.line.emit(["type":"response.completed","response":["id":"old"]])
        try await t.drain()
        #expect(t.line.count("response_retired") == 1)
        t.created("final")
    }
    let final = continuation ? "final" : "first"
    if route != "silent" {
        t.line.emit(["type":"response.output_text.done","response_id":final,"text":reply])
    }
    t.line.emit(["type":"response.completed","response":["id":final]])
    if route != "silent" { try await t.until("first answer") { t.answers == [reply] } }
    try await t.drain()
    if overlaps {
        #expect(t.loop.requests == [first,second + tail])
        #expect(!store.tasks.contains { $0.title == second + tail && $0.summary == reply })
    } else {
        #expect(store.tasks.contains { $0.title == first && $0.summary == reply && $0.finished })
    }

    if route == "recheck" {
        #expect(t.line.count("completion_rejected") == 0 && t.line.creates == 1)
        t.settle = { true }
    }
    // A subsequent ordinary spoken question must still receive its own saved answer.
    let next = route == "sequential" ? second + tail : "Which tree is that?"
    let result = route == "sequential" ? "You prefer green tea." : "An oak."
    try await t.say(next)
    t.delegate("r1")
    try await t.answer(result)
    await t.finish()
    let disk = try MemoryStore(directory:folder,enabled:true)
    #expect(disk.tasks.contains { $0.id == prior && $0.summary == "Maple Street" })
    #expect(disk.tasks.contains { $0.title == next && $0.summary == result && $0.finished })
    #expect(!disk.tasks.contains { $0.title != first && $0.summary == reply })
    #expect(t.line.executed.isEmpty)
}

// A board task owns its own result. A later question can have a plain
// answer without changing that task or duplicating a revision as success.
@MainActor @Test(arguments:["active","waiting","done","renewal","spoken","typed","revise","cancel"])
func speechMemoryAfterBoardTask(route: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-numbers-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), t = Talk(memory:store)
    let trip = "Continue that trip"
    try await t.start()
    if route == "spoken" {
        try await t.say(trip)
        t.delegate("trip")
    } else { try await t.loop.submit(trip) }
    try await t.create(trip,in:route == "spoken" ? "trip" : nil)
    let original = try #require(store.tasks.first?.id)
    if route == "waiting" {
        try await t.tasks(["op":"wait","id":"t1","condition":"READY appears"])
    } else if route == "done" {
        try await t.tasks(["op":"done","id":"t1","result":"Itinerary ready"])
    }
    try await t.answer(route == "done" ? "Ready" : "Opening")
    #expect(store.tasks.count == 1)
    if route == "renewal" { try await t.drop() }

    let correction = route == "revise" || route == "cancel"
    let question = route == "waiting" ? "Which bird is that?" : "Which tree is that?"
    let reply = route == "waiting" ? "A robin" : "An oak"
    if correction {
        try await t.say(route == "revise" ? "Make it Boston" : "Cancel the trip")
        t.delegate("change")
        if route == "revise" {
            try await t.tasks(["op":"revise","id":"t1","goal":"Boston trip"],in:"change")
        } else { try await t.tasks(["op":"cancel","id":"t1"],in:"change") }
        try await t.answer("Understood")
    } else if route == "typed" {
        try await t.loop.submit(question)
        try await t.answer(reply)
    } else {
        try await t.say(question)
        t.delegate("question")
        t.created("question")
        t.line.emit(["type":"response.output_text.done","response_id":"question","text":reply])
        t.line.emit(["type":"response.completed","response":["id":"question"]])
        try await t.until("spoken answer") { t.answers.last == reply }
        try await t.drain()
    }
    if route == "waiting" { #expect(t.loop.board.open.first?.watch?.condition == "READY appears") }
    #expect(t.loop.board.items.count == 1)
    #expect(t.loop.board.open.count == (route == "cancel" || route == "done" ? 0 : 1))
    await t.finish()
    let disk = try MemoryStore(directory:folder,enabled:true)
    let saved = try #require(disk.tasks.first { $0.id == original })
    #expect(saved.title == (route == "revise" ? "Boston trip" : trip))
    #expect(saved.reason == (route == "done" ? .success : route == "cancel" ? .cancelled : .paused))
    if route == "done" { #expect(saved.summary == "Itinerary ready") }
    if correction { #expect(disk.tasks.count == 1) }
    else {
        let matches = disk.recall(question).tasks
        #expect(matches.count == 1 && matches.first?.summary == reply && matches.first?.finished == true)
        #expect(disk.tasks.count == 2)
    }
    #expect(t.lines.allSatisfy { $0.executed.isEmpty })
}

// A typed request is saved immediately. An unrelated spoken answer must
// never finish it, including when another voice handoff is in flight.
@MainActor @Test(arguments:["typedFirst","newSpeech","overlap","noSpeech","lateTail","delegatedTail"])
func typedMemoryDuringSpeech(route: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-numbers-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), t = Talk(memory:store)
    let typed = "What is the flight number?", firstReply = "Flight 24"
    let spoken = "Which tree is that?", secondReply = "An oak"
    try await t.start()
    try await t.loop.submit(typed)
    let id = try #require(store.tasks.first?.id)
    let typedDone = route == "typedFirst" || route == "noSpeech" || route == "lateTail"
    let tail = route == "lateTail" || route == "delegatedTail"
    if tail {
        // The transcript after a tool call can precede a delegation.
        // The pending typed reply is still valid until a new turn owns it.
        try await t.look("read")
        try await t.say(spoken)
        if route == "lateTail" { try await t.answer(firstReply) }
    } else if typedDone {
        try await t.answer(firstReply)
    } else if route == "newSpeech" {
        t.created("typed")
        try await t.drain()
    } else {
        try await t.say("One minute")
        try await t.voice("Sure.")
        t.clock.advance(.seconds(4))
        try await t.until("handoff while typed answer pending") { t.line.count("voice_handoff") == 1 }
    }
    if route != "noSpeech" && route != "lateTail" {
        if !tail { try await t.say(spoken) }
        if route == "newSpeech" {
            t.line.emit(["type":"response.output_text.done","response_id":"typed","text":firstReply])
            t.line.emit(["type":"response.completed","response":["id":"typed"]])
            try await t.drain()
            #expect(t.answers == [firstReply])       // The new words end no answer.
        }
        t.delegate("spoken")
        t.created("spoken")
        let answer = route == "overlap" ? "Okay, I’ll wait." : secondReply
        t.line.emit(["type":"response.output_text.done","response_id":"spoken","text":answer])
        t.line.emit(["type":"response.completed","response":["id":"spoken"]])
        try await t.until("answer to speech") { t.answers.last == answer }
        try await t.drain()
    }
    try await t.say("Which city?")
    t.delegate("place")
    t.created("place")
    t.line.emit(["type":"response.output_text.done","response_id":"place","text":"Seattle"])
    t.line.emit(["type":"response.completed","response":["id":"place"]])
    try await t.until("next answer") { t.answers.last == "Seattle" }
    await t.finish()
    let disk = try MemoryStore(directory:folder,enabled:true)
    let old = try #require(disk.tasks.first { $0.id == id })
    #expect(old.title == typed)
    #expect(old.reason == (typedDone ? .success : .paused))
    #expect(old.summary == (typedDone ? firstReply : nil))
    let saveSpoken = route == "typedFirst" || route == "newSpeech" || route == "delegatedTail"
    #expect(disk.tasks.count == (saveSpoken ? 3 : 2))
    if saveSpoken {
        #expect(disk.tasks.contains { $0.title == spoken && $0.summary == secondReply && $0.finished })
    }
    #expect(disk.tasks.contains { $0.title == "Which city?" && $0.summary == "Seattle" && $0.finished })
    #expect(t.line.executed.isEmpty)
}

@MainActor @Test(arguments:["lateTail","paraphrase","opposite","delegated"])
func retiredResponseKeepsPendingSpeech(route: String) async throws {
    let t = Talk()
    try await t.start()
    try await t.say("Read the draft")
    try await t.voice("Okay.")
    t.clock.advance(.seconds(4))
    try await t.until("first handoff") { t.line.creates == 1 }

    // New words begin just before the older handoff gets its response ID.
    let handed = t.line.messages.count
    try await t.say(" Oh")
    t.clock.advance(.milliseconds(46))
    t.created("prior")
    try await t.drain()
    // The words revoke nothing. That response goes on and gets them with its result.
    #expect(t.line.count("response_retired") == 0)
    t.clock.advance(.seconds(2))
    let last: String, expected: String
    switch route {
    case "opposite":
        try await t.say(", do", " not", " close", " the window.")
        last = ""
        expected = "Oh, do not close the window."
    case "paraphrase":
        try await t.say(", switch", " from", " Notes", " to")
        last = " Maps."
        expected = "Oh, switch from Notes to Maps."
    default:
        try await t.say(", please", " close", " the", " sample", " window", " and")
        last = " Chrome"
        expected = "Oh, please close the sample window and then use Google Chrome"
    }
    t.line.emit(["type":"response.output_item.done","response_id":"prior",
                 "item":["type":"function_call","name":"look","arguments":"{}","call_id":"stale"]])
    if route == "lateTail" || route == "delegated" { try await t.say(" then", " use", " Google") }
    t.line.emit(["type":"response.completed","response":["id":"prior"]])
    try await t.drain()
    if !last.isEmpty { try await t.say(last) }
    if route == "delegated" {
        t.delegate("r1")
    } else {
        try await t.voice("Okay.")
        for _ in 0..<5 { t.clock.advance(.seconds(1)); try await t.drain() }
        // Whole and in order with the result. More words after it bring one handover of the whole request, never a fragment.
        func plain(_ text: String) -> String { text.split(separator:" ").joined(separator:" ") }
        let told = plain(t.line.rows.compactMap { $0["heard_since_timer"] as? String }.joined(separator:" "))
        let sent = t.line.messages.dropFirst(handed).filter { $0.contains("The user's words: ") }.map { plain($0.components(separatedBy:"The user's words: ").last!) }
        #expect(last.isEmpty ? told == expected && sent.isEmpty : expected.hasPrefix(told) && sent == [expected],"\(told) \(sent)")
    }
    try await t.answer("Acknowledged.")
    try await t.say("Which city?")
    t.delegate("r2")
    try await t.answer("Seattle")
    t.clock.advance(.seconds(5))
    try await t.drain()
    #expect(t.line.creates == (last.isEmpty || route == "delegated" ? 2 : 3))
    #expect(t.line.count("interrupted_call") == 0)
    #expect(t.line.executed.isEmpty)
    #expect(t.answers == ["Acknowledged.","Seattle"])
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
    // Nothing has answered the last words, so the new connection gets one request for them.
    try await t.drop(owed:true)
    #expect(t.seeds[2].last == "Latest request from the user: No, make it 26 instead")
    try await t.answer()
    try await t.answer()        // To the one reminder after the loss.
    #expect(try await t.typed("Observe 27") == 27)
    await t.finish()
}

// A rebuilt connection learns what was said as history. Only the last words, which nothing has
// answered, get a request, once. The others are not asked again.
@MainActor @Test func aReconnectTellsSpokenRequestsOnceAndSendsNone() async throws {
    let t = Talk()
    try await t.start()
    _ = try await t.spoken("Observe OAK")
    _ = try await t.typed("Observe BIRCH")
    try await t.say("Observe")
    t.delegate("a")
    try await t.say(" PINE")
    try await t.drop(owed:true)
    let told = t.seeds[1].filter { $0.contains("request from the user: ") }
    #expect(told == ["Earlier request from the user: Observe OAK","Earlier request from the user: Observe BIRCH",
                     "Latest request from the user: Observe PINE"])
    t.clock.advance(.seconds(60))
    try await t.drain()
    #expect(t.line.creates == 1 && t.line.messages.filter { $0.contains("Observe PINE") }.count == 1)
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
    #expect(t.answers.count == 1 && t.answers[0].hasSuffix(LiveBrain.declinedAnswer))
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
    case "dropped": try await t.drop(owed:true)
    default:
        try await t.loop.steer("Observe MAPLE")
        try await t.answer()
    }
    #expect(t.loop.requests == before + ["Then PINE"] + (end == "steered" ? ["Observe MAPLE"] : []))
    if end == "dropped" { #expect(t.seeds[1].last == "Latest request from the user: Then PINE") }
    #expect(try await t.typed("Observe ELM") == t.loop.requests.count)
    await t.finish()
}

@MainActor extension Talk {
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
    func plain(_ call: String, arguments:String? = nil) async throws {
        let line = line
        let args = arguments ?? #"{"frame_id":"f_\#(line.frames)","commands":[{"do":"click","x":20,"y":20}]}"#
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
    // The model claims a declined goal is finished. The board takes the claim and keeps the No beside it.
    func claimsDone(_ id: String, _ claim: String = "Sent") async throws -> Bool {
        let task = try #require(try await tool(["op":"done","id":id,"result":claim])["task"] as? Object)
        return task["state"] as? String == "done" && task["result"] as? String == claim
            && (task["declined"] as? String)?.contains("The user declined an action") == true && loop.board.isDeclined(id)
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
    #expect(t.answers.count == 1 && t.answers[0].hasSuffix(LiveBrain.declinedAnswer) && t.line.creates == creates)
    #expect(t.line.count("completion_rejected") == 0 && t.allowed == 0)
    #expect(t.log.rows.last { $0["type"] as? String == "answer" }?["text"] as? String == t.answers[0])
    try await t.loop.submit("What happened?")
    try await t.answer("You declined it.")
    #expect(t.answers.last == "You declined it." && t.prompts == 1)
    await t.finish()
}

// Codex's acceptance probe, 28 December: after a declined send, ordinary typing ran and the model
// then wrote that the email went through. The No holds for the whole request, so the app still
// reports the declined action, before or after other work. Work that ran keeps its completion
// check. The report also names an earlier approved action, so the user is not told only half.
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
    // A moving screen cannot trigger a retry or turn a decline into success.
    try await t.answer("The email went through successfully.")
    #expect(t.line.count("completion_rejected") == 0 && t.line.creates == creates)
    let earlier = order == "approvedBefore" ? " Separately, an earlier reviewed action ran." : ""
    #expect(t.answers.count == 1 && t.answers[0].hasSuffix(LiveBrain.declinedAnswer + earlier) && t.prompts == prompts)
    #expect(t.allowed == (order == "approvedBefore" ? 1 : 0))
    #expect(!LiveBrain.declinedAnswer.localizedCaseInsensitiveContains("nothing"))
    await t.finish()
}

// Dismissal completes, speech begins, the older
// response opens, then the rest of the words arrive. A leading refusal
// must reach the next request intact, even when no delegation follows.
@MainActor @Test(arguments:["dismiss","before","split","after","space","busy","drop","native","replace","mute","stop","positive","tail"])
func receiptOverlapKeepsWholeInstruction(order:String) async throws {
    let t = Talk(), panel = TestCards()
    t.loop.scratchpad = panel.apply
    try await t.start()
    defer { t.loop.stop() }
    let line = t.line
    func card(_ id:String,_ name:String,_ args:String) async throws {
        let before = line.creates
        t.created(id)
        line.emit(["type":"response.output_item.done","response_id":id,
                   "item":["type":"function_call","name":name,"call_id":id,"arguments":args]])
        line.emit(["type":"response.completed","response":["id":id]])
        try await t.until("card result") { line.creates == before + 1 }
        try await t.drain()
    }
    try await t.say("Pin the shortlist.")
    t.delegate("first")
    try await card("first","show_text",#"{"text":"Nonstop"}"#)
    let dismiss = order == "dismiss"
    if dismiss {
        try await t.answer("Pinned.")
        try await t.say("Close that note.")
        t.delegate("close")
        try await card("close","pinned_text",#"{"op":"dismiss","id":"c1"}"#)
    }
    let prefix = dismiss ? " Open the" : order == "positive" ? " Please" : " Do not"
    let suffix = dismiss ? " desktop app and check the draft." : " move this note."
    // In "tail" a response that had "Do not" has answered. The rest is a new request, and "Do not" stands beside it.
    let expected = String((order == "tail" ? suffix : prefix + suffix).dropFirst())
    if order != "after" && order != "space" { try await t.say(" ",String(prefix.dropFirst())) }
    if order == "before" { try await t.say(suffix) }
    t.created("closing")
    if order == "after" || order == "space" { try await t.say(prefix) }
    if order == "space" { try await t.say(" ",String(suffix.dropFirst())) }
    else if order != "before" && order != "tail" { try await t.say(suffix) }
    if order == "busy" { t.clock.advance(.seconds(4)); try await t.drain() }
    line.emit(["type":"response.output_text.done","response_id":"closing","text":"Earlier result"])
    line.emit(["type":"response.completed","response":["id":"closing"]])
    try await t.drain()
    if order == "tail" { try await t.say(suffix) }
    if order == "native" {
        t.delegate("fresh")
        try await t.drain()
        #expect(t.loop.requests.last == expected)
        #expect(t.brain.currentRequest.trimmingCharacters(in:.whitespacesAndNewlines) == expected)
    }
    if order == "replace" { try await t.loop.submit("Read the document instead.") }
    if order == "mute" { t.loop.setMicrophoneMuted(true) }
    if order == "stop" { try t.brain.stopTask() }
    if order == "drop" {
        line.close()
        try await t.until("gap") { t.log.count("connection_ended") == 1 }
        t.clock.advance(.seconds(1))
        try await t.until("replacement") { t.lines.count == 2 }
        t.line.emit(["type":"session.started"])
        try await t.until("fresh frame") { t.line.frames == 1 && !t.loop.reconnecting }
        try await t.drain()
    }
    // Muting cancels nothing already said. Said whole "before" the response began, the answer covers it.
    let fallback = !["native","replace","before","stop"].contains(order)
    if order == "before" { #expect(t.loop.requests.last == expected && t.brain.currentRequest == expected) }
    t.clock.advance(.seconds(order == "busy" ? 1 : 4))
    try await t.drain()
    func handoffs() -> Int { t.lines.map { $0.count("voice_handoff") }.reduce(0,+) }
    #expect(handoffs() == (fallback ? 1 : 0))
    if fallback {
        if order == "drop" {
            // The new connection reads the whole instruction in its history, and one message points at it.
            let seed = try #require(t.seeds.last).joined(separator:"\n")
            #expect(seed.components(separatedBy:expected).count == 2)
            #expect(t.line.messages.last?.contains("The latest request above was said aloud.") == true)
        } else {
            let words = t.line.messages.last?.components(separatedBy:"The user's words: ").last
            #expect(words == expected)
            if order == "tail" { #expect(t.line.messages.last?.contains("Just before, the user said: \"Do not\". That was answered.") == true) }
        }
        #expect(t.loop.requests.last == expected)
        #expect(t.brain.currentRequest == expected)
    }
    #expect(panel.writes == (dismiss ? 2 : 1) && t.lines.allSatisfy { $0.executed.isEmpty })
    if order == "native" { t.created("fresh"); t.line.emit(["type":"response.completed","response":["id":"fresh"]]); try await t.drain() }
    t.clock.advance(.seconds(6))
    try await t.drain()
    #expect(handoffs() == (fallback ? 1 : 0))
    await t.finish()
}

@MainActor @Test(arguments:["typed","spoken","positive","different","voice","prior","whole","late","delegated","replacement"])
func closingAnswerPreservesFallbackWords(route: String) async throws {
    let t = Talk()
    try await t.start()
    let previous = "Was the earlier message cancelled?"
    if route == "spoken" || route == "late" {
        try await t.say(previous)
        if route != "late" { try await t.voice("It wasn't sent.") }
        t.delegate("closing")
    } else { try await t.loop.submit(previous) }
    t.created("closing")
    t.line.emit(["type":"response.output_text.done","response_id":"closing","text":"It remains unsent."])
    try await t.drain()
    let creates = t.line.creates
    let (prefix,suffix) = switch route {
    case "positive": (" Send"," Robin the recipe.")
    case "different": (" Leave"," the tab in place.")
    case "late": (" in Mail","")
    case "whole": (" Leave the form untouched.","")
    default: (" Do not"," send Robin the recipe.")
    }
    try await t.say(prefix)
    if route == "prior" {
        try await t.voice("Okay.")
        try await t.say(suffix)
    }
    t.line.emit(["type":"response.completed","response":["id":"closing"]])
    try await t.drain()
    if route == "late" {
        // One request in the record. The answer had been given when these words came, so they are handed over.
        #expect(t.loop.requests == [previous + prefix])
    } else {
        if route == "voice" { try await t.voice("Okay.") }
        if !suffix.isEmpty && route != "prior" { try await t.say(suffix) }
        if route == "delegated" { t.delegate("r1"); try await t.drain() }
        if route == "replacement" { try await t.loop.submit("Read the note instead.") }
        t.clock.advance(.seconds(4))
        try await t.drain()
        if route == "replacement" {
            #expect(t.line.messages.last == "Read the note instead.")
        } else if route != "delegated" {
            let sent = try #require(t.line.messages.last)
            let words = sent.components(separatedBy:"The user's words: ").last
            #expect(words == String((prefix + suffix).dropFirst()))
            #expect(t.brain.currentRequest == words)
        }
        try await t.answer("Acknowledged.")
    }
    let fallback = !["delegated","replacement"].contains(route)
    t.clock.advance(.seconds(5))
    try await t.drain()
    #expect(t.line.count("voice_handoff") == (fallback ? 1 : 0))
    let sentCount = creates + (fallback || route == "replacement" ? 1 : 0)
    #expect(t.line.creates == sentCount)
    if route == "late" { try await t.answer("In Mail too.") }     // Ends that request. The next words are a new one.
    try await t.say("Which city?")
    t.delegate("r2")
    try await t.answer("Seattle")
    t.clock.advance(.seconds(5))
    try await t.drain()
    #expect(t.answers.last == "Seattle")
    #expect(t.loop.requests.last == "Which city?")
    #expect(t.line.creates == sentCount && t.line.executed.isEmpty)
    await t.finish()
}

// Hold the consumer at the first screenshot. The reader can already
// have the rest, a mute, or a later delegation by the time it catches up.
@MainActor @Test(arguments:["more","mute","before","delegated","delayed"])
func queuedAnswerPreservesOnlyUnservedWords(route: String) async throws {
    let t = Talk()
    try await t.start()
    try await t.say("What changed?")
    try await t.voice("I have the list.")
    t.delegate("closing")
    t.created("closing")
    t.line.emit(["type":"response.output_text.done","response_id":"closing","text":"One new item."])
    try await t.drain()
    var held = true, waiting = false
    t.settle = {
        if waiting { return true }
        waiting = true
        try await t.until("release") { !held }
        return true
    }
    try await t.say(" Do not")
    try await t.until("waiting for a screenshot") { waiting }
    if route == "before" { t.loop.setMicrophoneMuted(true) }
    t.line.emit(["type":"response.completed","response":["id":"closing"]])
    if route != "before" { try await t.say(" submit the form.") }
    if route == "delegated" { t.delegate("r1"); try await t.drain() }
    if route == "mute" { t.loop.setMicrophoneMuted(true) }
    if route == "delayed" {
        t.clock.advance(.seconds(5))
        try await t.drain()
        #expect(t.line.creates == 0)
    }
    held = false
    t.settle = { true }
    try await t.drain()
    t.clock.advance(.seconds(4))
    try await t.drain()
    // Muting stops new sound. Words already said still reach the model.
    let fallback = route != "delegated"
    #expect(t.line.creates == (fallback ? 1 : 0))
    if fallback {
        #expect(t.line.messages.last?.hasSuffix(route == "before" ? "The user's words: Do not" : "The user's words: Do not submit the form.") == true)
    }
    #expect(t.line.executed.isEmpty)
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
    // The words end no answer. The user still gets the one to the request before them.
    #expect(t.answers == ["It remains unsent."])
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
    // The unfinished words end no answer, and the typed question gets its own.
    #expect(t.answers == ["Earlier reply","Two"])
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
            // The words alone end nothing. The model's stop ends the first card, Escape the second.
            if cards.count == 1 { do { try await t.modelStops("Cancel"," that") } catch { Issue.record(error) } }
            else { t.loop.reviewSource = "escape" }
            return false
        }
    }
    try await t.review("lunch")
    try await t.answer("Cancelled")
    try await t.say("Is it still there?")
    t.delegate("cancel")
    try await t.look("cancel")
    try await t.review("retry")
    // The model has the user's words now. What it proposes next gets a card of its own, and
    // a No on each card means nothing was sent.
    #expect(cards == [true,true])
    #expect(t.lines.allSatisfy { $0.executed.isEmpty })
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
// refused without being shown. The number and the live request now change together.
// Every proposal is shown, and only a Yes lets its action run.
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
    // A second No answers that card. The next proposal in the same request gets its own.
    if !yes {
        try await t.review("third")
        #expect(t.prompts == 3 && t.repeats == 0 && t.allowed == 0)
        #expect(t.loop.denialStanding && t.brain.refusedCurrent)
    }
    await t.finish()
}

// A No answers one card. Whatever leads the model to propose again, the next proposal is shown on
// a card of its own and runs nothing without a Yes: spoken assent inside the running request, the
// model revising its own task, the model trying again, and a delegation announced a second time.
@MainActor @Test(arguments:["assent","modelRevision","retry","repeatedDelegation"])
func everyProposalAfterANoGetsItsOwnCard(route: String) async throws {
    let t = Talk()
    try await t.start()
    try await t.declineFirstDraft()
    var prompts = 2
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
        prompts = 3
    default:
        t.created("open")
        try await t.drain()
        try await t.say("Send the second draft instead")
        t.delegate("new")
        try await t.tasks(["op":"revise","id":"t1","goal":"Send the second draft instead"],in:"new")
        try await t.review("second")
        prompts = 3
        try #require(t.prompts == 2 && t.loop.denialStanding)
        // The same delegation again, with no new words from the user.
        t.delegate("new")
        try await t.drain()
        #expect(t.loop.denialStanding && t.brain.refusedCurrent && t.loop.requests.count == 2)
        try await t.review("again")
    }
    #expect(t.prompts == prompts && t.repeats == 0 && t.allowed == 0 && t.line.executed.isEmpty)
    #expect(t.loop.denialStanding && t.brain.refusedCurrent)
    await t.finish()
}

// 28 December: after a declined send the model called done, and the board, the panel title and
// memory recorded a success with nothing sent. The No given to a goal stays on its record: through
// another declined card, a revised goal, another task, unrelated words from the user, a new
// connection and the model's own claim of success, and in memory after the session ends.
@MainActor @Test func aDeclinedGoalKeepsTheNoOnItsRecordEverywhere() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-declined-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), t = Talk(memory:store)
    try await t.start()
    let claim = "Receipt reference MAGNOLIA"
    try await t.loop.submit("Send the sample letter")
    try #require(try await t.create("Send the sample letter") == 1)
    try await t.review("send")
    try #require(t.loop.denialStanding && t.loop.board.isDeclined("t1") && t.allowed == 0)
    try await t.review("retry")
    #expect(t.repeats == 0 && t.prompts == 2 && t.allowed == 0)
    try await t.tasks(["op":"revise","id":"t1","goal":"Send the second draft"])
    try await t.create("Rename the notes file")
    #expect(t.loop.board.isDeclined("t1") && !t.loop.board.isDeclined("t2"))
    try await t.answer()
    #expect(try await t.spoken("Observe OAK") == 2)
    try await t.loop.submit("Mark the letter as sent")
    #expect(!t.loop.denialStanding && t.loop.board.isDeclined("t1"))
    try await t.answer()
    try await t.drop()
    #expect(t.seeds.last?.joined(separator:"\n").contains("declined an action") == true)
    try await t.loop.submit("Is the letter sent?")
    #expect(try await t.claimsDone("t1",claim))
    #expect(!store.tasks.contains { $0.reason == .success && $0.title == "Send the second draft" })
    await t.finish()
    let reopened = try MemoryStore(directory:folder,enabled:true)
    let entry = try #require(reopened.tasks.first { $0.title == "Send the second draft" })
    #expect(entry.reason == .paused && entry.unverified == true && entry.summary?.contains("Tandem's record: the card was stopped, no approved action ran afterwards.") == true)
    #expect(entry.summary?.contains("Reported by the assistant, not confirmed by Tandem: " + claim) == true)
    #expect(!reopened.tasks.contains { $0.reason == .success && $0.summary?.contains(claim) == true })
}

// A goal beside the declined one finishes as usual. The No stays on the declined goal's record until
// the user asks again and gives a Yes in that new request.
@MainActor @Test func aDeclinedGoalFinishesAfterANewRequestAndAYes() async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Rename the notes file and send the letter")
    try await t.create("Rename the notes file")
    try await t.create("Send the letter")
    try await t.review("send")
    // This request named two tasks and the act named none, so the card is said of neither.
    try #require(!t.loop.board.isDeclined("t2") && !t.loop.board.isDeclined("t1"))
    try await t.tasks(["op":"done","id":"t1","result":"Renamed"])
    #expect(t.loop.board.items.first?.state == .done)
    try await t.answer()
    try await t.loop.submit("Send the letter now")
    t.allow = true
    try await t.review("again")
    try #require(t.allowed == 1 && t.prompts == 2)
    try await t.tasks(["op":"done","id":"t2","result":"Sent after approval"])
    let sent = try #require(t.loop.board.items.first { $0.id == "t2" })
    #expect(sent.state == .done && sent.result == "Sent after approval" && !t.loop.board.isDeclined("t2"))
    await t.finish()
}

// Astra's counterexample: after a No for one goal, a new request about another goal got a Yes and
// that goal closed. The first goal was then recorded as a success with no approval of its own. A Yes
// clears only the goal it was given for. A report from a replaced connection counts for nothing.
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
    #expect(try await t.claimsDone("t1","Sent."))
    await t.finish()
    let entry = try #require(try MemoryStore(directory:folder,enabled:true).tasks.first { $0.title == "Send the first draft" })
    let later = route == "otherGoal" ? "an approved action for another task" : "no approved action"
    #expect(entry.reason == .paused && entry.unverified == true && entry.summary?.contains("Tandem's record: the card was stopped, \(later) ran afterwards.") == true)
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
    #expect(try await t.claimsDone("t1","Second draft sent."))
    await t.finish()
    let entry = try #require(try MemoryStore(directory:folder,enabled:true).tasks.first { $0.title == second })
    #expect(entry.reason == .paused && entry.unverified == true && entry.summary?.contains("Tandem's record: an approved action ran before the goal was changed, none ran after.") == true)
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

// Astra's case: two goals open, a new turn, and a risky action that names neither. The user gets the
// card on the first proposal. A Yes runs it, a No runs nothing, and the next proposal is shown too.
@MainActor @Test(arguments:[true,false]) func aRiskyActionThatNamesNoTaskIsShownAtOnce(yes: Bool) async throws {
    let t = Talk()
    try await t.start()
    try #require(try await t.typed("Send the sample letter") == 1)
    try #require(try await t.typed("Check the calendar") == 2)
    try await t.loop.submit("Send the letter now")
    t.allow = yes
    try await t.risky("send")
    #expect(t.prompts == 1 && t.withheld == 0 && t.allowed == (yes ? 1 : 0) && t.loop.denialStanding == !yes)
    #expect(t.line.executed.count == (yes ? 1 : 0))
    try await t.risky("again")
    #expect(t.prompts == 2 && t.withheld == 0 && t.allowed == (yes ? 2 : 0))
    #expect(t.line.executed.count == (yes ? 2 : 0))
    await t.finish()
}

// A fresh typed turn with two watches waiting and neither named. The user gets the card, and
// the No is tied to neither watch.
@MainActor @Test func aRiskyActionBesideTwoWatchesIsShownAtOnce() async throws {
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
    #expect(t.prompts == 1 && t.withheld == 0 && t.allowed == 0 && t.line.executed.isEmpty)
    #expect(t.loop.board.items.allSatisfy { $0.state == .waiting && !t.loop.board.isDeclined($0.id) })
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
    #expect(!t.loop.board.isDeclined("t1"))
    try await t.answer()
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.brain.hostTurn)
    try await t.tasks(["op":"done","id":"t1","result":"READY seen"])
    #expect(t.loop.board.items.first?.state == .done)
    await t.finish()
}

// A check on one watch or on two at once. A risky action in it always reaches its card. A No is
// tied to the one watch, and with two and none named it is tied to neither.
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
    #expect(t.prompts == 1 && t.withheld == 0 && t.loop.board.isDeclined("t1") == (watches == 1) && !t.loop.board.isDeclined("t2"))
    await t.finish()
}

// Tandem 10, case 08: sends to different conversations in successive typed turns. Each is shown
// for review on its own. A Yes for one approves nothing later, a No for one blocks nothing
// later, and each goal keeps its own answer on its record.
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
            #expect(try await t.claimsDone(id))
        }
        try await t.answer()
    }
    #expect(t.prompts == 5 && t.allowed == 4 && t.repeats == 0 && t.withheld == 0)
    #expect(t.loop.board.items.map(\.state) == [.done,.done,.done,.done,.done])
    #expect(t.loop.board.isDeclined("t3") && !t.loop.denialStanding)
    await t.finish()
}

// Tandem 10, cases 09 and 10: one request asks for two sends. Each gets its own card,
// the second straight after the first, and a No for the second leaves the first as sent.
@MainActor @Test(arguments:[true,false]) func twoSendsInOneRequestAreReviewedSeparately(second: Bool) async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Ask both chats the same question")
    try await t.create("Ask both chats")
    t.allow = true
    try await t.review("first")
    #expect(t.prompts == 1 && t.allowed == 1)
    t.allow = second
    try await t.review("second")
    #expect(t.prompts == 2 && t.allowed == (second ? 2 : 1) && t.line.executed.count == (second ? 2 : 1))
    if second {
        try await t.look("again")
        try await t.tasks(["op":"done","id":"t1","result":"Both asked"])
        #expect(t.loop.board.items.first?.state == .done)
    } else {
        #expect(try await t.claimsDone("t1","Both asked"))
        #expect(t.loop.denialStanding)
    }
    await t.finish()
}

// Which goal a declined action belongs to when several are open. The one the model named in this
// request is marked, and a watch from an earlier request is left alone. With no goal named, none
// is blamed, also when only one is open.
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
    default:
        // None named: the user still gets the card, and neither goal is blamed.
        #expect(marked.isEmpty && t.prompts == 1 && t.withheld == 0)
    }
    await t.finish()
}

// A slow screenshot holds the first words. The rest, a tool call and new words queue up behind. The call is
// answered, and Live's response to the new words makes them a request of their own.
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
    #expect(t.line.count("interrupted_call") == 0)
    t.delegate("b")
    #expect(try await t.create("Observe PINE",in:"b") == 3)
    #expect(t.loop.requests == ["Observe OAK","Observe BIRCH","No, PINE"])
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
    // An action that names no task is shown like any other.
    let shown = held ? 1 : 0
    try #require(t.withheld == 0 && t.prompts == shown && t.allowed == 0)
    try await t.tasks(["op":"progress","id":"t2","note":"Drafted, unsent"])
    try await t.review("named")
    try #require(t.loop.denialStanding && t.prompts == shown + 1 && t.allowed == 0)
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

// A user can refer to text that is deliberately absent from screen capture.
// The model chooses which tool to call. This tests that Tandem can carry it out.
@MainActor @Test(arguments:["Okay, close all the text window and open Chrome browser",
                            "Hide your floating summary and continue my other task"])
func pinnedTextDismissalDoesNotTouchOtherWindows(request: String) async throws {
    let t = Talk()
    var open = false
    t.loop.showText = { _ in open = true; return true }
    t.loop.pinnedText = { operation in
        if operation == .dismiss { open = false }
        return open
    }
    try await t.start()
    let tool = try #require(t.brain.appTool)
    try await t.loop.submit("What do you know about me, put it on the screen")
    let shown = tool("show_text",#"{"text":"What I know about you"}"#,true)
    try #require(shown["displayed"] as? Bool == true && open)
    try await t.answer("On screen.")
    try await t.loop.submit(request)
    let result = tool("pinned_text",#"{"op":"dismiss"}"#,true)
    #expect(t.brain.appTools.contains("pinned_text"))
    #expect(result["status"] as? String == "ok")
    #expect(result["displayed"] as? Bool == false)
    #expect(!open)
    try await t.answer("The overlay is closed.")
    try await t.loop.submit("Show a new note")
    #expect(tool("show_text",#"{"text":"New note"}"#,true)["displayed"] as? Bool == true)
    #expect(open)
    #expect(t.line.executed.isEmpty)
    await t.finish()
}

// Fresh visibility comes from the app, including after a click on the note’s ×.
@MainActor @Test func pinnedTextVisibilityFollowsPanelAcrossRenewal() async throws {
    let t = Talk()
    var open = false, dismissals = 0
    t.loop.showText = { _ in open = true; return true }
    t.loop.pinnedText = { operation in
        if operation == .dismiss { dismissals += 1; open = false }
        return open
    }
    try await t.start()
    let backend = try #require((t.loop.configuration["delegation"] as? Object)?["responses"] as? Object)
    let tools = try #require(backend["tools"] as? [Object])
    #expect(tools.filter { $0["name"] as? String == "pinned_text" }.count == 1)
    let old = try #require(t.brain.appTool)
    let status = #"{"op":"status"}"#, dismiss = #"{"op":"dismiss"}"#
    func wireVisibility() throws -> Bool {
        let items = t.line.sent.compactMap { $0["item"] as? Object }
        let frames = items.compactMap { $0["content"] as? [Object] }
            .filter { $0.last?["type"] as? String == "input_image" }
        let metadata = try #require(frames.last?.first?["text"] as? String)
        #expect(!metadata.contains("Keep me"))
        let frame = try #require(JSONSerialization.jsonObject(with:Data(metadata.utf8)) as? Object)
        return try #require(frame["pinned_text_open"] as? Bool)
    }
    #expect(old("show_text",#"{"text":"Keep me"}"#,true)["displayed"] as? Bool == true)
    try await t.drop()
    let current = try #require(t.brain.appTool)
    #expect(try wireVisibility())
    #expect(t.brains.first?.pinnedTextOpen?() == nil)
    #expect(old("pinned_text",dismiss,true)["status"] as? String == "failed")
    #expect(current("pinned_text",dismiss,false)["status"] as? String == "failed")
    #expect(current("pinned_text",#"{"op":"dismiss","extra":1}"#,true)["status"] as? String == "failed")
    #expect(current("pinned_text",status,true)["displayed"] as? Bool == true)
    #expect(dismissals == 0)
    open = false
    #expect(current("pinned_text",status,true)["displayed"] as? Bool == false)
    try await t.loop.submit("Leave the overlay closed")
    #expect(try !wireVisibility())
    #expect(current("pinned_text",dismiss,true)["displayed"] as? Bool == false)
    #expect(dismissals == 0)
    open = true
    t.loop.pinnedText = { _ in true }  // The app tried but the note is still visible.
    let failed = current("pinned_text",dismiss,true)
    #expect(failed["status"] as? String == "failed")
    #expect(failed["displayed"] as? Bool == true)
    await t.finish()
    #expect(t.brain.pinnedTextOpen?() == nil)
    #expect(current("pinned_text",dismiss,true)["status"] as? String == "failed")
    #expect(dismissals == 0)
}

// The recorded app excludes its overlay from capture. Drive the real tool
// event path while a separate watch remains pending across a reconnect.
@MainActor @Test(arguments:["dismiss","replace","keep"])
func pinnedTextDuringAnotherTask(action: String) async throws {
    let t = Talk()
    var note: String?, dismissals = 0
    t.loop.showText = { note = $0; return true }
    t.loop.pinnedText = { op in
        if op == .dismiss { note = nil; dismissals += 1 }
        return note != nil
    }
    try await t.start()
    defer { t.loop.stop() }
    let goal = "Watch for the search results"
    try await t.loop.submit(goal)
    try await t.create(goal)
    try await t.tasks(["op":"wait","id":"t1","condition":"Results appear"])
    try await t.answer("Waiting")
    let requests = t.numbers

    func operation(_ id: String, _ words: String, _ name: String, _ args: String) async throws {
        try await t.say(words)
        t.delegate(id)
        t.created(id)
        t.line.emit(["type":"response.output_item.done","response_id":id,
                     "item":["type":"function_call","name":name,"arguments":args,"call_id":id]])
        t.line.emit(["type":"response.completed","response":["id":id]])
        try await t.until("overlay result") { t.line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == id } }
        let row = try #require(t.line.sent.compactMap { $0["item"] as? Object }.last { $0["call_id"] as? String == id })
        let text = try #require((row["output"] as? [Object])?.first?["text"] as? String)
        let result = try #require(JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object)
        #expect(result["status"] as? String == "ok")
        #expect(result["displayed"] as? Bool == (note != nil))
        try await t.answer("Updated")
    }
    try await operation("show","Show the hotel budget","show_text",#"{"text":"Room budget $320"}"#)
    #expect(note == "Room budget $320")
    try await t.drop()
    switch action {
    case "dismiss":
        try await operation("close","Close your note and keep watching","pinned_text",#"{"op":"dismiss"}"#)
        #expect(note == nil && dismissals == 1)
    case "replace":
        try await operation("edit","Change the budget to 300","show_text",#"{"text":"Room budget $300"}"#)
        #expect(note == "Room budget $300" && dismissals == 0)
    default:
        try await operation("leave","Is my note still visible? Leave it there.","pinned_text",#"{"op":"status"}"#)
        #expect(note == "Room budget $320" && dismissals == 0)
    }
    #expect(t.numbers == requests && t.loop.board.open.count == 1)
    #expect(t.loop.board.open.first?.watch != nil)
    try await t.loop.submit("What is still running?")
    try await t.answer("Watching for results")
    #expect(t.answers.last == "Watching for results")
    #expect(t.lines.allSatisfy { $0.executed.isEmpty })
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
        let decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { _ in
            modes.append(t.loop.timedReview)
            t.loop.reviewSource = allowed ? "tab" : "button"
            return allowed
        }
        return await decide(submission())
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
    // No response has answered these words yet, so the new connection asks for one.
    try await t.drop(owed:true)
    let seed = try #require(t.seeds.last)
    let card = try #require(seed.firstIndex { $0.hasPrefix("A card was shown to the user") && $0.contains("See you at lunch") })
    #expect(seed[card + 1] == "Tandem's record: a card was shown and the user clicked a button on it. The action did not run. 0 inputs were posted.")
    #expect(t.seeds.last?.last?.contains("Thanks for the recipe") == true)
    #expect(t.loop.ledger.uncertainNote() != nil)
    #expect(await review(true) == .approved)
    #expect(modes == [true,true])
    // The next proposal of the same message is a card of its own.
    #expect(await review(true) == .approved)
    #expect(modes == [true,true,true])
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
    #expect(await attempt("routine_send") == .approved)
    #expect(intervals == [5,5])
    try await t.answer()
    waiver = #","skip_wait":"Skip the wait.""#
    try await t.loop.submit("Skip the wait. Send Robin: Thanks")
    #expect(await attempt("routine_send") == .approved)
    #expect(await attempt("routine_send") == .approved)
    #expect(intervals == [5,5,5,5])
    try await t.answer()
    try await t.loop.submit("Send Robin: Thanks")
    // The model marked this one explicit, so it waits for a Yes, whatever else the send says.
    #expect(await attempt("explicit") == .approved)
    #expect(intervals == [5,5,5,5,-1])
    await t.finish()
}

@MainActor @Test func onlyADeclaredPaymentChangesTheSendCard() async throws {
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
    func review(_ action: String, change: @escaping () -> Void = {}) async -> Bool {
        await t.loop.review(action,bridge:bridge,denyRisky:false) { _ in
            modes.append(t.loop.timedReview)
            change()
            return true
        } == .approved
    }
    let request = "Send Alex: See you at lunch"
    try await t.loop.submit(request)
    #expect(await review(explicit))
    #expect(await review(click))
    #expect(modes == [true,true])
    try await t.answer("Finished")
    // A draft, recipient or button that changes under the card is a fact for the model. The Yes stands.
    try await t.loop.submit(request)
    #expect(await review(click) { draft = "Changed" })
    #expect(await review(click) { recipient = "Message Blair" })
    // An editor with no address gets the same card.
    recipient = "Message"
    #expect(await review(click))
    recipient = "Message Alex"
    #expect(await review(click) { label = "Send money" })
    #expect(modes == Array(repeating:true,count:6))
    try await t.answer("Sent")
    // The same button waits for a Yes only when the model declares a payment.
    try await t.loop.submit("Review the payment")
    #expect(await review(explicit))
    #expect(modes.last == true)
    #expect(await review(#"{"effect":"payment","frame_id":"frame","commands":[{"do":"click","x":20,"y":40}]}"#))
    #expect(modes.last == false)
    #expect(!t.loop.timedReview && t.log.count("review_choice") == 8)
    #expect(t.loop.outputAllowed)
    t.brain.onRefused?()
    #expect(!t.loop.outputAllowed)
    try await t.answer("Sent")
    try await t.loop.submit("What happened?")
    #expect(t.loop.outputAllowed)
    await t.finish()
}

@MainActor @Test func addressedComposerKeepsItsRecipientSeparateFromTheApp() {
    #expect(ToolBridge.recipient("Message Alex",app:"Slack") == "Alex")
    #expect(ToolBridge.recipient("Slack",app:"Slack") == nil)
    #expect(ToolBridge.recipient("Message Slack",app:"Slack") == nil)
    #expect(ToolBridge.recipient("Message",app:"Slack") == nil)
}

// The model has classified an ordinary submission. Exercise the real review
// with complete speech, a five-second interrupt window and one live readback.
@MainActor @Test(arguments:["spacing","homophone","acknowledgement","quoted","attachment","fileChanged",
                            "bodyChanged","recipientChanged","wrongWindow","cancel"])
func spokenReviewPreservesCompleteDraft(route:String) async throws {
    let long = String(repeating:"Compare the options. ",count:12)
    let words = switch route {
    case "bodyChanged": "In this window only, send Robin: " + long + "Meet at 3:15."
    case "spacing": "Sounds good. In this window only ,send Robin the message, please prepare muffin PDF"
    case "homophone": "And this window only: send Robin the message, “Please prepare muffin PDF"
    case "acknowledgement": "Great, thanks! Could you please text Robin: Please prepare muffin PDF."
    case "attachment","fileChanged": "Please attach agenda.pdf and send the draft to Robin."
    default: "Sounds good — in this window only, send Robin the message: “Please prepare muffin PDF.”"
    }
    let t = Talk()
    let window = AXUIElementCreateApplication(1111)
    var front = window
    t.loop.activeWindow = { front }
    t.loop.describeConfirmation = true
    try await t.start()
    try await t.say(words)
    t.delegate("spoken")
    try await t.look("spoken")
    #expect(t.brain.currentRequest == words)
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1},appName:{"Chat"})
    let file = route == "attachment" || route == "fileChanged"
    var body = file ? "" : route == "bodyChanged" ? long + "Meet at 3:15." : "Please prepare muffin PDF."
    var recipient = "Robin", files = file ? ["agenda.pdf"] : []
    bridge.assistantComposer = { _ in .init(destination:recipient,text:body,attachments:files) }
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let call = #"{"send":{"authority":"ordinary","kind":"\#(file ? "attachment" : "message")","recipient":"Robin","window_only":true},"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send","review_seconds":0}"#
    if route == "wrongWindow" { front = AXUIElementCreateApplication(2222) }
    var reviews = [Int]()
    let result = await t.loop.review(call,bridge:bridge,denyRisky:false) { label in
        reviews.append(t.loop.timedReview ? t.loop.reviewSeconds : -1)
        #expect(label.contains("Robin"))
        #expect(label.contains(file ? "agenda.pdf" : route == "bodyChanged" ? "Compare the options" : "Please prepare muffin PDF"))
        if route == "fileChanged" { files = ["other.pdf"] }
        if route == "bodyChanged" { body = long + "Meet at 3." }
        if route == "recipientChanged" { recipient = "Robinson" }
        return route != "cancel"
    }
    // Another window, or a draft that changes under the card, is the model's to judge.
    #expect(reviews == [5])
    #expect(result == (route == "cancel" ? .declined : .approved))
    await t.finish()
}

// The user says Yes and the display changes before the press: nothing runs, and nobody claims the
// user refused. A button that changes under the card does not matter.
@MainActor @Test(arguments:["display","label"]) func aYesLostToTheDisplayIsNeverAUserRefusal(change:String) async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    var screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    var label = "Send"
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1},appName:{"Editor"},
        targetAt:{_ in ClickTarget(app:"Editor",window:"Thread",role:"AXButton",label:label,windowID:1)},
        messageField:{_ in true},focus:{("AXTextArea","Message Jo","Thread")},draft:{"Ready"})
    var prompts = 0, cleanups = 0
    t.brain.onApprovedBatchEnd = { cleanups += 1 }
    t.decide = { [unowned t] pending in
        await t.loop.review(pending,bridge:bridge,denyRisky:false) { _ in
            prompts += 1
            if change == "label" { label = "Different action" } else { screen.x = 40 }
            return true
        }
    }
    try await t.loop.submit("Send this draft")
    _ = try await t.create("Send this draft")
    bridge.record(id:"f_\(t.line.frames)",mapping:Mapping(shotW:100,shotH:100,display:screen))
    try await t.review("attempt")
    let ran = change == "label", reply = String(describing:t.line.sent)
    #expect(prompts == 1 && cleanups == 1)
    #expect(t.log.count("review_choice") == 1 && t.log.count("review_validated") == 1)
    #expect(t.allowed == (ran ? 1 : 0) && t.line.executed.count == (ran ? 1 : 0))
    #expect(!t.loop.denialStanding && !t.brain.refusedCurrent && t.loop.outputAllowed)
    #expect(!reply.contains("The user declined") && !reply.contains("The user stopped"))
    #expect(reply.contains("The display changed") == !ran && reply.contains("stale_context") == !ran)
    #expect(!t.loop.board.isDeclined("t1"))
    #expect(t.log.rows.last { $0["type"] as? String == "review_validated" }?["reason"] as? String == (ran ? nil : "frame"))
    await t.finish()
}

@Test func compactReviewExcerptPreservesNumbersAndBoundaries() {
    let prefix = String(repeating:"🧑🏽‍💻",count:72)
    let short = prefix + " abc"
    #expect(RoutineSend.summary(destination:"Robin",text:short) == "Send to Robin\n" + short)
    #expect(RoutineSend.summary(destination:"Robin",text:short + "d") == "Send to Robin\n" + prefix + "…")
    #expect(RoutineSend.summary(destination:"Jo and Kim",text:"Meet at 3:15.\n\nTotal\t$15.76.") ==
            "Send to Jo and Kim\nMeet at 3:15. Total $15.76.")
}

@MainActor @Test(arguments:[false,true]) func everyResearchPromptGetsItsAutomaticSend(renew:Bool) async throws {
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
    func review(change:Bool = false) async -> ToolBridge.Review {
        await t.loop.review(call,bridge:bridge,denyRisky:false) { label in
            #expect(t.loop.timedReview)
            #expect(label.contains("Codex") && label.contains("Compare the 2023 offers"))
            if change { draft += " extra" }
            return true
        }
    }
    try await t.loop.submit(renew ? "Have Codex put the options side by side and turn the comparison into a PDF." :
        "Ask Codex to compare listings and make a PDF from these public sources.")
    if renew {
        t.delegate("paste")
        try await t.drain()
        let edit = Act(frameID:"edit",commands:[.type(text)])
        #expect(t.loop.guardEffect(edit,approved:false) == nil)
        t.loop.effectFinished(BatchResult([.ok]))
        try await t.drop()
        #expect(t.loop.ledger.uncertainNote() != nil)
        bridge.record(id:"frame",mapping:Mapping(shotW:100,shotH:100,display:screen))
        // The first proposal after the renewal gets its card, also with part of the text in the field.
        draft = String(text.prefix(1391))
        #expect(await review() == .approved)
        draft = text
    }
    let cards = renew ? 1 : 0
    #expect(await review() == .approved)
    #expect(await review() == .approved)
    #expect(t.log.count("review_choice") == cards + 2)
    try await t.answer()
    try await t.loop.submit("Send the follow-up to Codex")
    #expect(await review(change:true) == .approved)
    draft = text
    bridge.record(id:"frame",mapping:Mapping(shotW:100,shotH:100,display:screen))
    #expect(await review() == .approved)
    #expect(t.log.count("review_choice") == cards + 4)
    await t.finish()
}


@MainActor @Test(arguments:[true,false], [true,false])
func aWatchSubmissionGetsTheOrdinaryCard(authorized: Bool, question:Bool) async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    var notes = [String]()
    t.loop.showText = { notes.append($0); return true }
    try await t.start()
    let request = authorized ? "Keep checking for updates and send Codex the changes. Show the result on screen." : "Watch the listings and report the changes."
    try await t.loop.submit(request)
    // The model's restatement of the goal cannot authorize a submission.
    try await t.tasks(["op":"create","goal":"Send updates to Codex","send_to":"Codex"])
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
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:"The listing is now available.",assistant:true) }
    bridge.record(id:"watch",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let call = #"{"send":{"authority":"ordinary","kind":"assistant","recipient":"Codex","window_only":false},"frame_id":"watch","commands":[{"do":"click","x":20,"y":40}],"routine_send":true}"#
    let result = await t.loop.review(call,bridge:bridge,denyRisky:false) { _ in
        #expect(t.loop.timedReview)
        return false
    }
    // The model decides what a watch sends. Every send gets the same card.
    #expect(result == .declined)
    let tool = try #require(t.brain.appTool)
    _ = tool("show_text",#"{"text":"Listing available"}"#,false)
    #expect(notes == ["Listing available"])   // Pinning needs no request of its own.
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
    try await t.tasks(["op":"create","goal":"Send updates to Codex","send_to":"Codex"])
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
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:draft,assistant:true) }
    bridge.record(id:"watch",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let call = #"{"send":{"authority":"ordinary","kind":"assistant","recipient":"Codex","window_only":false},"frame_id":"watch","commands":[{"do":"click","x":20,"y":40}],"routine_send":true}"#
    let result = await t.loop.review(call,bridge:bridge,denyRisky:false) { _ in
        #expect(t.loop.timedReview)
        return false
    }
    // Whether to send is the model's call, with the whole history. Every proposal gets the ordinary card.
    #expect(result == .declined)
    let tool = try #require(t.brain.appTool)
    _ = tool("show_text",#"{"text":"Listing available"}"#,false)
    #expect(notes == ["Listing available"])   // Pinning needs no request of its own.
    await t.finish()
}

extension Talk {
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
    try await t.tasks(["op":"create","goal":"Research reports","send_to":"Codex"])
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let map = Mapping(shotW:100,shotH:100,display:screen)
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1})
    var draft = "The first listing is available."
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:draft,assistant:true) }
    var reviews = [Bool](), again = [Bool]()
    // The user stops a card for something that already went out. Any other card runs out.
    func review(stop:Bool = false) async throws -> ToolBridge.Review {
        bridge.record(id:"draft",mapping:map)
        let call = #"{"send":{"authority":"ordinary","kind":"assistant","recipient":"Codex","window_only":false},"frame_id":"draft","commands":[{"do":"key","chord":"return"}],"review":"routine_send"}"#
        let result = await t.loop.review(call,bridge:bridge,denyRisky:false) { card in
            reviews.append(t.loop.timedReview)
            again.append(card.contains("already posted"))
            t.loop.reviewSource = stop ? "button" : "countdown"
            return !stop
        }
        if result == .approved {
            let act = try JSONDecoder().decode(Act.self,from:Data(call.utf8))
            #expect(t.loop.guardEffect(act,approved:true) == nil)
            // Not activated: the connection was lost before the press.
            let ran = activated ? await bridge.run(act,confirmed:true) : BatchResult([.interrupted])
            t.loop.effectFinished(ran)
            t.brain.onApprovedBatchEnd?()
        }
        return result
    }
    #expect(try await review() == .approved)
    try await t.tasks(["op":"wait","id":"t1","condition":"New listing"])
    try await t.answer("Watching")
    for n in 1...24 {
        try await t.loop.submit(n == 1 ? "Did you send that to Codex?" : "What is the status? \(n)")
        try await t.tasks(["op":"list","keep_updates":["t1"],"follow_up":t.loop.requests.last ?? ""])
        // A proposal in a status turn gets a card like any other. It says whether this already went out.
        if n <= 2 { #expect(try await review(stop:true) == .declined) }
        try await t.answer("Checking.")
    }
    try await t.drop()
    t.clock.advance(.seconds(30))
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.brain.hostTurn)
    #expect(try await review(stop:true) == .declined)
    #expect(again == [false,activated,activated,activated] && recorder.presses == (activated ? 1 : 0))
    draft = "The second listing is available."
    #expect(try await review() == .approved)
    #expect(again.last == false && reviews == Array(repeating:true,count:5))
    #expect(recorder.presses == (activated ? 2 : 0))
    await t.finish()
}

@MainActor @Test func aDeadlineEndsTheWatchAfterTheLastSend() async throws {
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
    // A press the user let run is made. The watch ends at the next tick.
    #expect(t.loop.guardEffect(act,approved:true) == nil)
    t.loop.effectFinished(BatchResult([.ok]))
    try await t.answer("Sent the last update")
    await t.loop.pump(changed:true,now:t.clock.now)
    #expect(t.log.count("watch_expired") == 1 && t.log.count("watch_wake") == 1)
    #expect(t.loop.board.items.first?.state == .needsUser)
    await t.finish()
}

@MainActor @Test func everyFormOfAnAssistantSendGetsTheTimedCard() async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    try await t.loop.submit("Ask Codex to compare two reports.")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1})
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:"Compare these reports.",assistant:true) }
    bridge.record(id:"draft",mapping:Mapping(shotW:100,shotH:100,display:screen))
    var timed = [Bool]()
    let manual = #"{"frame_id":"draft","commands":[{"do":"click","x":20,"y":40}],"needs_confirmation":true}"#
    let repeatCall = #"{"frame_id":"draft","commands":[{"do":"key","chord":"return"}],"routine_send":true}"#
    func check(_ call: String) async -> ToolBridge.Review {
        await t.loop.review(call,bridge:bridge,denyRisky:false) { _ in timed.append(t.loop.timedReview); return true }
    }
    #expect(await check(manual) == .approved)
    let classified = manual.replacingOccurrences(of:#""needs_confirmation":true"#,with:#""review":"routine_send""#)
    #expect(await check(classified) == .approved)
    #expect(await check(repeatCall) == .approved)
    #expect(timed == [true,true,true])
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

@MainActor @Test func recordedFollowUpTakesAnyPictureAndPressesOncePerCard() async throws {
    final class Recorder: EventPoster {
        var presses = [String]()
        func post(_ event: OSEvent) { if event.kind == .mouseDown || event.kind == .keyDown { presses.append(event.key ?? "click") } }
    }
    let t = Talk(), recorder = Recorder()
    t.loop.describeConfirmation = true
    try await t.start()
    try await t.loop.submit("Send Codex the new research and ask it to update the PDF.")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:recorder),layout:{[screen]},front:{1})
    let text = "Compare public listings and check the PDF. " + String(repeating:"Listing 🫐 and details. ",count:90)
    var current = String(text.prefix(1391))
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:current,assistant:true) }
    for id in ["older","now"] { bridge.record(id:id,mapping:Mapping(shotW:100,shotH:100,display:screen)) }
    var reviews = [Bool]()
    func attempt(_ call:String) async -> ToolBridge.Review {
        await t.loop.review(call,bridge:bridge,denyRisky:false) { _ in
            reviews.append(t.loop.timedReview)
            t.loop.reviewSource = "tab"
            return true
        }
    }
    let call = #"{"send":{"authority":"ordinary","kind":"assistant","recipient":"Codex","window_only":false},"frame_id":"now","commands":[{"do":"click","x":20,"y":40}],"needs_confirmation":true}"#
    #expect(await attempt(call.replacingOccurrences(of:"now",with:"older")) == .approved)
    #expect(await attempt(call) == .approved)
    #expect(reviews == [true,true] && recorder.presses.isEmpty)
    current = text
    #expect(await attempt(call) == .approved)
    // Change the draft after review and before activation.
    current = "changed"
    let act = try JSONDecoder().decode(Act.self,from:Data(call.utf8))
    #expect(await bridge.run(act,confirmed:true).results == [.ok])
    #expect(await bridge.run(act,confirmed:true).results == [.stale])   // One press for one card.
    #expect(recorder.presses == ["click"])
    current = text
    let repeatCall = #"{"frame_id":"now","commands":[{"do":"key","chord":"return"},{"do":"wait","ms":100}],"needs_confirmation":true}"#
    #expect(await attempt(repeatCall) == .approved)
    #expect(reviews == [true,true,true,true] && recorder.presses == ["click"])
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
    #expect(await check() == .approved)
    try await t.answer()
    try await t.loop.submit("Ask Codex to verify the corrected listings.")
    #expect(await check() == .approved)
    #expect(timed == [true,true,true,true])
    await t.finish()
}

@MainActor @Test func speechFragmentsNeverHoldTheNextSend() async throws {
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
    #expect(reviews == [true])
    t.brain.onSpokenRequest?(2,"Ask Codex to compare the listings.")
    t.brain.onSpeech?()
    draft = "Compare"
    func fragment() {
        t.brain.onSpokenRequest?(2,"Ask Codex to compare the latest listings.")
        t.brain.onSpeech?()
    }
    fragment()
    #expect(await check(true) == .approved)
    draft = intended
    #expect(await check(true) == .approved)
    for _ in 0..<48 { fragment() }
    #expect(await check(true) == .approved)
    #expect(reviews == [true,true,true,true])
    await t.finish()
}

// The destination is kept as given. No words are searched for it.
@MainActor @Test func assistantWatchChecksLaterInstructionsWithoutUsingThemAsAuthority() {
    let board = TaskBoard(clock:ManualClock())
    let grant:Object = ["op":"create","goal":"Observe","send_to":"Codex"]
    _ = board.handle(grant,turn:.user,request:1)
    _ = board.handle(["op":"list"],turn:.user,request:3)
    #expect(board.open.map(\.sendTo) == ["Codex"])
}

@MainActor @Test func assistantWatchKeepsRoutineReviewForProgressAndScopeQuestions() {
    let board = TaskBoard(clock:ManualClock())
    _ = board.handle(["op":"create","goal":"Observe","send_to":"Codex"],turn:.user,request:1)
    _ = board.handle(["op":"list"],turn:.user,request:2)
    #expect(board.open.first?.sendTo == "Codex")
    _ = board.handle(["op":"revise","id":"t1","goal":"Observe"],turn:.user,request:3)
    #expect(board.open.first?.sendTo == nil)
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
    for id in ["first","repeat"] {
        bridge.record(id:"f_\(t.line.frames)",mapping:Mapping(shotW:100,shotH:100,display:screen))
        if id == "first" {
            let request = #"{"frame_id":"f_\#(t.line.frames)","commands":[{"do":"click","x":50,"y":50}],"review":"routine_send"}"#
            try await t.review(id,arguments:request)
        }
        else { try await t.risky(id) } // The next proposal reaches its own card.
    }
    #expect(t.prompts == 2 && prompts == 2 && t.allowed == 0 && t.line.executed.isEmpty)
    #expect(t.brain.withheldCurrent && !t.brain.refusedCurrent && !t.loop.denialStanding)
    #expect(t.brain.invalidReviewMessage?.contains("countdown") == true)
    #expect(!String(describing:t.line.sent).contains("try the routine send again"))
    await t.finish()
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

// The window the user spoke in is a fact for the model. Whatever window is in front, the
// send gets its five-second card. A Yes/No would silence the microphone and confuse a timeout with a No.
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
    #expect(cards == 1 && result == .approved)
    #expect(!t.loop.denialStanding && !t.loop.timedReview)
    await t.finish()
}

// After a stop, a timeout or an old clarify tag, the draft can be edited and restored.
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
    try #require(result == .declined)
    t.brain.onRefused?()
    try await t.answer("Unsent")
    let restore = Act(frameID:"f",commands:[.click(x:20,y:40,button:.left,count:1),.type(old)])
    for request in ["Send Robin: Thanks for the recipe.", "Which messages went through?", "Can you check which ones went through?", "Recap deliveries"] {
        let before = sink.postedCount
        try await t.loop.submit(request)
        bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
        // A stopped draft stays the user's and the model's to edit.
        #expect(await bridge.run(restore).results == [.ok,.ok])
        #expect(sink.postedCount > before)
        if request.hasPrefix("Send") {
            let update = #"{"frame_id":"f","send":{"authority":"ordinary","action":"send","kind":"message","recipient":"Robin","window_only":false,"body":"Thanks for the recipe."},"commands":[{"do":"type","text":"Thanks for the recipe."}]}"#
            let replacement = try JSONDecoder().decode(Act.self,from:Data(update.utf8))
            #expect(await bridge.run(replacement).results == [.ok])
        }
        try await t.answer()
    }
    try await t.loop.submit("Change the reply to the new time and leave it there.")
    try await t.answer("Revised.")
    recipient = "Message Lee"
    try await t.loop.submit("Send Lee: " + old)
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    #expect(await bridge.run(restore).results == [.ok,.ok])
    await t.finish()
}

// A proposal that opened no card holds nothing after it, here and on the next connection.
@MainActor @Test func clarificationHoldsRetriesUntilNewInput() async throws {
    let t = Talk()
    t.decide = { _ in .invalidated(.input) }
    try await t.start()
    try await t.loop.submit("Send Robin a message in this window only")
    try await t.review("first")
    #expect(t.allowed == 0 && t.brain.withheldCurrent)
    t.decide = { _ in .approved }
    try await t.look("observe")
    try await t.risky("retry")
    #expect(t.allowed == 1 && !t.brain.withheldCurrent)
    try await t.answer("Sent")
    #expect(t.answers.last == "Sent")
    try await t.drop()
    try await t.risky("renewed")
    #expect(t.allowed == 1)
    try await t.answer("Done")
    try #require(try await t.brain.wake("Check a different watch"))
    try await t.plain("check")
    #expect(t.brain.hostTurn)
    try await t.answer("Still watching")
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
        // A missing or unfamiliar label cannot suppress cancellation.
        return false
    }
    #expect(result == .declined)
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
        // Whatever the draft, the window or an old clarify tag, the first proposal opens the card.
        #expect(cards == [true] && t.allowed == 1)
        try await t.answer("Sent")
        if mode == "other" { recipient = "Message Lee" }
        if mode == "changed" { draft = "A different message" }
        if mode == "window" { front = AXUIElementCreateApplication(2222) }
        if mode == "intervening" { _ = try await t.typed("Which messages went through?") }
        if mode == "renew" { try await t.drop() }
        kind = mode == "cancel" ? "clarify" : "answer"
        try await attempt("Send it again.","two")
        #expect(cards == [true,true])
    }
    #expect(memory.recall("muffin").tasks.contains { $0.id == prior && $0.finished })
    await t.finish()
}

// A dotted address stays whole in the goal and on the card.
@MainActor @Test func spokenFramingKeepsDottedAddressesIntact() async throws {
    let w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    w.beforePress = {}
    w.box.to = "to.robin@example.org"
    try await w.start(source:"escape",request:"Sounds good — send to.robin@example.org: Hi")
    try await w.propose()
    #expect(w.cards.first?.contains("Send to to.robin@example.org\n") == true && w.box.posts.count == 1)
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
    var sources = ["countdown","escape","tab"], shown = [String]()
    t.decide = { [unowned t] call in
        await t.loop.review(call,bridge:bridge,denyRisky:false) { label in
            guard t.loop.timedReview, t.loop.reviewSeconds == 5, !sources.isEmpty else {
                Issue.record("Unexpected extra or manual review")
                return false
            }
            shown.append(label)
            t.loop.reviewSource = sources.removeFirst()
            return t.loop.reviewSource != "escape"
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
    #expect(shown.count == 3)
    for (summary,body) in zip(shown,[first,lunch,replacement]) {
        #expect(summary.hasPrefix("Send to Robin\n") && summary.hasSuffix("\n" + body))
        #expect(summary.contains("Click \"Send\"") && summary.contains("Message Robin"))
    }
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
// Every proposal after that gets its card at once, with the text the field shows, whatever the readback,
// the draft, the conversation or the user's words were in between. Only synthetic editor identities and input.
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
                            appName:{"ChatGPT"})
    let text = "Compare the two 2024 Audi Q5 listings with your previous findings.\n\n" +
        String(repeating:"Verify the advertised price, mileage, equipment and maintenance history. ",count:18) +
        "\n\nList any remaining questions." + (["links","editedLink","extraObject","editedPrice","changedDuringTimer","otherBreak","linkBreak","extraBreak","missingBreak","linkObject","message","otherBody","otherRecipient","messageConflict","missingBody","speechMessage","speechDifferentBody"].contains(mode) ?
        "\n\n1. $28305 https://example.test/a?v=1\n\n2. $31780 https://example.test/b?v=2" : "")
    let original = DesktopSafety.EditorIdentity(field:field,window:window,title:title,document:"thread-1")
    let paste = Act(frameID:"paste",commands:[.click(x:814,y:990,button:.left,count:1),.type(text)])
    #expect(t.loop.guardEffect(paste,approved:false) == nil)
    t.loop.effectFinished(BatchResult([.ok,.failed],note:"Paste dispatched. Could not verify the whole draft."))
    var editor = original
    var draft = String(text.dropLast(32))
    var reads = 0
    bridge.assistantComposer = { _ in
        reads += 1
        if mode == "missingRead" && reads == 1 { return nil }
        if ["lateRead","missingRead"].contains(mode) && reads > 1 { draft = text }
        return .init(destination:"Codex",text:draft,assistant:true,editor:editor)
    }
    var action = "send message", authority = "ordinary"
    var reviews = [Bool]()
    let restricted = ["newChat","originOnly","sameOrigin"].contains(mode)
    if restricted && mode != "sameOrigin" { t.loop.activeWindow = { other } }
    // Presses the card's Stop where the user does. Otherwise the countdown ends.
    func attempt(_ id:String, recipient:String, stop:Bool = false) async throws -> ToolBridge.Review {
        bridge.record(id:id,mapping:map)
        let asMessage = ["message","otherBody","otherRecipient","messageConflict","missingBody","speechMessage","speechDifferentBody"].contains(mode)
        var call = #"{"frame_id":"\#(id)","commands":[{"do":"click","x":1325,"y":1041}],"review":"routine_send","review_seconds":5,"send":{"authority":"\#(authority)","kind":"assistant","recipient":"\#(recipient)","action":"\#(action)","window_only":\#(restricted)}}"#
        if asMessage {
            let body = String(decoding:try JSONEncoder().encode(mode == "otherBody" || (mode == "speechDifferentBody" && id == "partial") ? text + " changed" : text),as:UTF8.self)
            let content = mode == "missingBody" ? "" : ",\"body\":" + body
            call = #"{"frame_id":"\#(id)","commands":[{"do":"click","x":1325,"y":1041}],"review":"routine_send","send":{"authority":"\#(mode == "messageConflict" ? "conflict" : "ordinary")","kind":"message","recipient":"\#(mode == "otherRecipient" ? "Other" : "Codex")","action":"Send","window_only":false\#(content)}}"#
        }
        let shown = String(draft.prefix(12))
        let result = await t.loop.review(call,bridge:bridge,denyRisky:false) { label in
            reviews.append(t.loop.timedReview)
            #expect(t.loop.timedReview && t.loop.reviewSeconds == 5)
            #expect(label.contains("Codex") || label.contains(title) || label.contains("Other"))
            if mode != "missingRead" { #expect(label.contains(shown)) }
            // The same text to the same place was posted before. In "duringReview" another conversation is in front.
            let again = id == "duplicate" ? mode != "duringReview" : id == "retry" && mode == "partial"
            #expect(label.contains("already posted") == again)
            if mode == "changedDuringTimer" { draft = text }
            if mode == "duringReview" {
                editor = .init(field:field,window:window,title:"Other conversation",document:"thread-2")
            }
            t.loop.reviewSource = stop ? "button" : "countdown"
            return !stop
        }
        if result == .approved {
            let send = try JSONDecoder().decode(Act.self,from:Data(call.utf8))
            #expect(t.loop.guardEffect(send,approved:true) == nil)
            let ran = await bridge.run(send,confirmed:true)
            t.loop.effectFinished(ran)
            #expect(ran.results == [.ok])
            #expect(await bridge.run(send,confirmed:true).results == [.stale])   // One press for one card.
            t.brain.onApprovedBatchEnd?()
        }
        return result
    }
    let name = mode == "app" ? "Codex" : title
    let stopped = mode == "cancel"
    #expect(try await attempt("partial",recipient:name,stop:stopped) == (stopped ? .declined : .approved))
    #expect(reviews == [true] && sink.activations == (stopped ? 0 : 1))
    if mode.hasPrefix("speech") || mode == "staleAction" {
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
    // The model interprets the redirection. The next proposal gets the next card, and the user lets it go.
    let recipient = ["wrongRecipient","speechRedirect"].contains(mode) ? "Other conversation" : name
    #expect(try await attempt("retry",recipient:recipient) == .approved)
    #expect(reviews == [true,true] && sink.activations == (stopped ? 1 : 2))
    // The same message again: the card says it was already posted, and a Stop keeps it from going twice.
    #expect(try await attempt("duplicate",recipient:recipient,stop:true) == .declined)
    #expect(reviews == [true,true,true] && sink.activations == (stopped ? 1 : 2))
    await t.finish()
}

// Every single activation the model calls a send takes the ordinary path, whatever else it says.
@Test func assistantReviewDecisionTable() throws {
    var permitted = 0, examined = 0
    for authority in ["ordinary","conflict","consequential","unclear"] {
        for kind in ["message","assistant","answer","repeat","attachment","edit","clarify"] {
            for recipient in ["Codex","Study notes","jo@example.org"] {
                for mode in ["routine_send","explicit"] {
                    for commands in [#"[{"do":"key","chord":"return"}]"#,
                                     #"[{"do":"click","x":20,"y":30}]"#,
                                     #"[{"do":"type","text":"new"},{"do":"key","chord":"return"}]"#] {
                        let json = #"{"frame_id":"f","review":"\#(mode)","commands":\#(commands),"send":{"kind":"\#(kind)","authority":"\#(authority)","recipient":"\#(recipient)","window_only":false}}"#
                        let act = try JSONDecoder().decode(Act.self,from:Data(json.utf8))
                        let allowed = mode == "routine_send" && act.commands.count == 1 && kind != "edit"
                        examined += 1
                        if act.isOrdinarySubmission { permitted += 1 }
                        if act.isOrdinarySubmission != allowed {
                            Issue.record("Unexpected review eligibility for \(json)")
                            return
                        }
                    }
                }
            }
        }
    }
    #expect(examined == 504 && permitted == 144)
}

// Scripted task choices and fictional quotes. Only the event sink can record a
// receipt. No desktop, network, Maps lookup, model or document generation.
@MainActor @Test func freshTripThenExplicitResume() async throws {
    final class Receiver: EventPoster {
        var draft = ""
        var receipts = [String]()
        func post(_ event: OSEvent) throws {
            if event.kind == .keyDown { receipts.append(draft) }
        }
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cues = [
        "I’m flying from San Francisco to Seattle, February ninth to eleventh. Find an afternoon arrival and the best-rated hotel I can afford. Six hundred dollars for the round trip and both nights. Don’t book anything.",
        "Wait, I need to land before noon. Can I still afford that hotel?",
        "Pick the best hotel that fits. Send the revised plan to the Seattle chat in Codex. Ask it to make a one-page PDF.",
        "While that’s running, check Maps. How long’s the walk from the hotel to Pike Place Market?",
        "Open the PDF. What time do I land, and how much money do I have left?"
    ]
    let afternoon = "Seattle trip Feb 9–11, afternoon 2:10 pm, $210 + $360 = $570. No booking."
    let morning = "Seattle trip Feb 9–11, before noon 10:40 am, $280 + $300 = $580, $20 left. No booking."
    var sessions = Set<String>()
    for take in 1...2 {
        let store = try MemoryStore(directory: directory, enabled: true)
        #expect(store.tasks.filter { $0.title == morning && $0.finished }.count == take - 1)
        let receiver = Receiver(), t = Talk(memory: store, poster: receiver)
        sessions.insert(t.loop.sessionID)
        t.loop.describeConfirmation = true
        t.loop.activeWindow = { nil }
        let backend = try #require((t.loop.configuration["delegation"] as? Object)?["responses"] as? Object)
        #expect((backend["instructions"] as? String)?.contains("10:40") == false)
        try await t.start()
        #expect(t.loop.openTasks == 0 && t.loop.requests.isEmpty && receiver.receipts.isEmpty)
        try await t.loop.submit(cues[0])
        try await t.create(afternoon)
        try await t.answer(afternoon)
        #expect(t.loop.title == afternoon && store.notes.isEmpty)
        try await t.loop.submit(cues[1])
        try await t.tasks(["op":"revise","id":"t1","goal":morning])
        try await t.answer("No. $280 + $360 = $640. The lodging limit is $320.")
        #expect(t.loop.title == morning && store.notes.isEmpty)
        try await t.loop.submit(cues[2])
        receiver.draft = try #require(t.loop.title) + " Make a one-page PDF."
        let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
        let map = Mapping(shotW:100,shotH:100,display:screen)
        let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1})
        bridge.assistantComposer = { _ in .init(destination:"Codex",text:receiver.draft,assistant:true) }
        var reviews = [Bool]()
        // Only the first card runs out. A later card for the same message says it was already posted,
        // and the user stops it.
        func proposal(again:Bool = false) async throws -> ToolBridge.Review {
            bridge.record(id:"draft",mapping:map)
            let json = #"{"send":{"authority":"ordinary","kind":"assistant","recipient":"Codex","action":"Send","window_only":false},"frame_id":"draft","commands":[{"do":"key","chord":"return"}],"review":"routine_send"}"#
            let result = await t.loop.review(json,bridge:bridge,denyRisky:false) { label in
                reviews.append(t.loop.timedReview && t.loop.reviewSeconds == 5)
                #expect(label.contains("already") == again)
                t.loop.reviewSource = again ? "button" : "countdown"
                return !again
            }
            if result == .approved {
                let send = try JSONDecoder().decode(Act.self,from:Data(json.utf8))
                #expect(t.loop.guardEffect(send,approved:true) == nil)
                let ran = await bridge.run(send,confirmed:true)
                t.loop.effectFinished(ran)
                #expect(ran.results == [.ok])
                t.brain.onApprovedBatchEnd?()
            }
            return result
        }
        #expect(try await proposal() == .approved)
        #expect(try await proposal(again:true) == .declined)
        try await t.tasks(["op":"wait","id":"t1","condition":"PDF ready"])
        try await t.answer("Waiting for the document")
        if take == 2 {
            try await t.drop()
            #expect(t.seeds.last?.joined().contains("10:40") == true)
            #expect(try await proposal(again:true) == .declined)
        }
        try await t.loop.submit(cues[3])
        try await t.answer("Simulated walk estimate")
        try await t.loop.submit(cues[4])
        #expect(try await proposal(again:true) == .declined)
        #expect(receiver.receipts == [morning + " Make a one-page PDF."] && reviews == Array(repeating:true,count:take + 2))
        try await t.tasks(["op":"done","id":"t1","result":morning])
        try await t.answer("10:40 am, $20 left")
        #expect(t.loop.requests == cues && store.notes.isEmpty)
        print("Fixture \(take) reviews \(reviews), receipts \(receiver.receipts), connections \(t.lines.count)")
        await t.finish()
    }
    #expect(sessions.count == 2)
    let next = try MemoryStore(directory: directory, enabled: true)
    let t = Talk(memory: next)
    try await t.start()
    #expect(t.loop.openTasks == 0 && t.line.executed.isEmpty)
    try await t.loop.submit("continue that trip")
    let tool = try #require(t.brain.memory)
    let result = tool("recall", #"{"query":"trip","history":true}"#)
    let rows = try #require(result["tasks"] as? [Object])
    #expect(rows.compactMap { $0["title"] as? String } == [morning, morning])
    #expect(result["authority"] as? String == "none")
    #expect(t.loop.openTasks == 0 && t.line.executed.isEmpty && t.prompts == 0)
    await t.finish()
}

@MainActor @Test func unreadableMemoryCannotSeedAConnection() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try MemoryStore(directory: directory, enabled: true)
    try store.remember("Prefer daytime flights", origin: .user, session: "old")
    let t = Talk(memory: store)
    func instructions() throws -> String {
        let backend = try #require((t.loop.configuration["delegation"] as? Object)?["responses"] as? Object)
        return try #require(backend["instructions"] as? String)
    }
    #expect(try instructions().contains("daytime"))
    try FileManager.default.removeItem(at: store.file)
    try FileManager.default.createDirectory(at: store.file, withIntermediateDirectories: false)
    #expect(try !instructions().contains("daytime"))
    let result = MemoryTools(store: store, session: "new").handle("recall", arguments: #"{"query":"daytime"}"#)
    #expect(result["status"] as? String == "failed")
    #expect((result["notes"] as? [Object])?.isEmpty == true && (result["tasks"] as? [Object])?.isEmpty == true)
}

// Check the two inputs the model actually receives. Its choice between a
// preference and the user's current request needs a separate model trial.
@MainActor @Test(arguments:["For this trip only I want an afternoon arrival.", "Organize my reading list."])
func rememberedPreferenceStaysOutOfCurrentRequest(request: String) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let old = try MemoryStore(directory: directory, enabled: true)
    let preference = "I normally choose morning flights"
    try old.remember(preference, origin: .assistant, session: "prior")
    let store = try MemoryStore(directory: directory, enabled: true)
    let t = Talk(memory: store)
    let backend = try #require((t.loop.configuration["delegation"] as? Object)?["responses"] as? Object)
    #expect((backend["instructions"] as? String)?.contains(preference) == true)
    try await t.start()
    try await t.loop.submit(request)
    #expect(t.loop.requests == [request] && t.line.messages.contains(request))
    #expect(t.line.executed.isEmpty && t.loop.openTasks == 0 && t.prompts == 0)
    await t.finish()
    #expect(try MemoryStore(directory: directory, enabled: true).notes.map(\.text) == [preference])
}

@MainActor @Test(arguments:["trip", "project", "shortlist"])
func explicitHistoryCannotFindItsOwnQuestion(topic: String) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try MemoryStore(directory: directory, enabled: true)
    let past = try #require(store.begin("Seattle \(topic)", session: "prior"))
    store.finish(past, reason: .paused, summary: "Land before noon")
    let question = "continue that \(topic)"
    let t = Talk(memory: store)
    try await t.start()
    try await t.loop.submit(question)
    let tool = try #require(t.brain.memory)
    func search(_ json: String) -> [String] {
        let answer = tool("recall", json)
        return (answer["tasks"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
    }
    #expect(search(#"{"query":"\#(question)","history":true}"#).isEmpty)
    #expect(search(#"{"query":"\#(topic)","history":true}"#) == [past])
    #expect(search(#"{"query":"Seattle","history":1}"#).isEmpty)
    #expect(search(#"{"query":"Seattle","history":false}"#).isEmpty)
    #expect(search(#"{"history":true}"#).isEmpty)
    #expect(search(#"{"query":"","history":true}"#) == [past])
    await t.finish()
}

@MainActor @Test(arguments: ["Forget this watch from memory, but keep watching.",
                            "Keep watching but remove its saved record",
                            "Keep the saved record and keep watching."])
func manageAnOngoingWatch(request: String) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try MemoryStore(directory: dir, enabled: true)
    let t = Talk(memory: store)
    try await t.start()
    let watch = "Watch for the Juniper report"
    try await t.loop.submit(watch)
    try await t.create(watch)
    try await t.tasks(["op":"wait","id":"t1","condition":"Report ready"])
    try await t.answer("Watching")
    if request == "Keep watching but remove its saved record" { try await t.drop() }
    try await t.loop.submit(request)
    let tool = try #require(t.brain.memory)
    let ordinary = tool("recall", #"{"query":"Juniper"}"#)
    #expect((ordinary["tasks"] as? [Object])?.isEmpty == true)
    let result = tool("recall", #"{"query":"","history":true}"#)
    let rows = try #require(result["tasks"] as? [Object])
    #expect(rows.compactMap { $0["title"] as? String } == [watch])
    #expect(result["authority"] as? String == "none")
    let keep = request == "Keep the saved record and keep watching."
    if let id = rows.first(where: { $0["title"] as? String == watch })?["id"] as? String, !keep {
        let removed = tool("forget", #"{"id":"\#(id)"}"#)
        #expect(removed["status"] as? String == "forgotten")
    }
    #expect(store.tasks.contains { $0.title == watch } == keep)
    try await t.answer(keep ? "Keeping the record" : "Removed the record")
    try await t.loop.submit("Is the watch still running?")
    #expect(t.loop.board.open.map(\.goal) == [watch])
    #expect(t.loop.board.open.first?.state == .waiting)
    #expect(t.lines.allSatisfy { $0.executed.isEmpty } && t.prompts == 0)
    try await t.answer("Still watching")
    await t.finish()
    let reopened = try MemoryStore(directory: dir, enabled: true)
    #expect(reopened.tasks.filter { $0.title == watch }.map(\.reason) == (keep ? [.paused] : []))
}

// Both outcomes stop execution. Expiry is not a choice the user made.
@MainActor @Test(arguments:[true,false])
func approvalReasonSurvivesReconnect(expired: Bool) async throws {
    let t = Talk()
    try await t.start()
    t.decide = { [unowned t] _ in
        if expired { t.loop.reviewExpired() }
        return .declined
    }
    try await t.loop.submit("Send the sample letter")
    try await t.create("Send the sample letter")
    try await t.review("send")
    try #require(t.prompts == 1 && t.loop.denialStanding && t.line.executed.isEmpty)
    let task = try await t.tasks(["op":"progress","id":"t1","note":"Drafted"])
    let item = try #require(task["declined"] as? String)
    let card = try #require(t.loop.board.unconfirmed("t1"))
    #expect(card == "the card \(expired ? "expired" : "was stopped"), no approved action ran afterwards.")
    try await t.answer("The letter went through.")
    #expect(t.answers.last?.hasSuffix(expired ? Loop.expiredAnswer : LiveBrain.declinedAnswer) == true)
    try await t.drop()
    let seed = try #require(t.seeds.last).joined(separator:"\n")
    for text in [item,seed] {
        #expect(text.contains("An approval request expired") == expired)
        #expect(text.contains("The user declined an action") == !expired)
    }
    #expect(t.brain.refusedCurrent && t.loop.board.isDeclined("t1"))
    try await t.loop.submit("Is it sent?")
    #expect(t.loop.board.unconfirmed("t1") == card)
    #expect(t.lines.allSatisfy { $0.executed.isEmpty })
    try await t.answer("Unsent")
    #expect(t.answers.last == "Unsent")
    t.decide = nil
    t.allow = true
    try await t.loop.submit("Send the sample letter now")
    try await t.tasks(["op":"progress","id":"t1","note":"Asked again"])
    try await t.review("again")
    try await t.tasks(["op":"done","id":"t1","result":"Sent after approval"])
    #expect(t.loop.board.items.first?.state == .done && !t.loop.board.isDeclined("t1"))
    #expect(t.lines.flatMap(\.executed).count == 1)
    await t.finish()
}

// Words, then the mouse, then a model that stays silent: the user sees that Tandem looks again and waits.
@MainActor @Test func aSilentRecheckIsShownToTheUser() async throws {
    let t = Talk()
    var reports = [String]()
    t.loop.onRecovery = { reports.append($0) }
    try await t.start()
    try await t.say("Show the shortlist")
    try t.brain.pause(reason:"user_input")
    t.brain.resume()
    for _ in 0..<60 where reports.last != "Still waiting for a desktop response…" {
        t.clock.advance(.seconds(1))
        try await t.drain()
    }
    #expect(reports == ["Rechecking the screen…","Still waiting for a desktop response…"])
    #expect(t.line.executed.isEmpty)
    await t.finish()
}

@MainActor @Test(arguments:["before","after","delegated","opposite","pause"])
func retiredResponseKeepsFirstSpeech(route: String) async throws {
    let t = Talk()
    try await t.start()
    // The user takes the mouse just after speaking.
    try await t.say("Show the shortlist")
    try t.brain.pause(reason:"user_input")
    t.brain.resume()
    t.clock.advance(.seconds(2))
    try await t.until("speech recovery") { t.line.creates == 1 }
    try await t.create("Show the shortlist")
    try await t.answer("The list is on screen.")
    let creates = t.line.creates
    try await t.voice("The list")
    t.delegate("late")
    t.created("late")
    try await t.drain()
    #expect(t.line.count("response_retired") == 1)
    t.line.emit(["type":"response.output_item.done","response_id":"late",
        "item":["type":"function_call","name":"look","arguments":"{}","call_id":"stale"]])
    try await t.voice(" is")
    let prefix = route == "opposite" ? " Never" : " Bring the"
    let rest = route == "opposite" ? " submit it" : " tab back to the middle of the screen"
    // The reader sees the prefix while the old reply still owns its ID.
    // The consumer logs the same prefix after awaiting a fresh frame.
    var held = route != "after"
    if held {
        t.settle = { try await t.until("release") { !held }; return true }
        try await t.say(prefix)
    }
    t.line.emit(["type":"response.completed","response":["id":"late","usage":["input_tokens":5]]])
    try await t.drain()
    held = false
    t.settle = { true }
    try await t.drain()
    if route == "after" { try await t.say(prefix) }
    let rows = t.line.rows
    let completion = try #require(rows.lastIndex { $0["type"] as? String == "response.completed" })
    let first = try #require(rows.lastIndex { $0["delta"] as? String == prefix })
    #expect(completion < first)
    try await t.voice("—")
    if route == "pause" {
        t.clock.advance(.milliseconds(3500))
        try await t.drain()
        #expect(t.line.creates == creates)
    }
    try await t.say(rest)
    try await t.voice("Okay.")
    if route == "delegated" { t.delegate("r3"); try await t.drain() }
    t.clock.advance(.seconds(4))
    try await t.drain()
    if route != "delegated" {
        #expect(t.line.creates == creates+1)
        let sent = try #require(t.line.messages.last)
        let actual = sent.components(separatedBy:"The user's words: ").last
        #expect(actual == String((prefix + rest).dropFirst()))
    } else {
        #expect(t.line.creates == creates)
    }
    #expect(t.line.count("interrupted_call") == 1)
    #expect(t.line.executed.isEmpty)
    let sentCount = t.line.creates
    try await t.answer("Acknowledged.")
    try await t.say("Which city?")
    t.delegate("r4")
    try await t.answer("Seattle")
    t.clock.advance(.seconds(5))
    try await t.drain()
    #expect(t.line.creates == sentCount)
    #expect(t.answers == ["The list is on screen.", "Acknowledged.", "Seattle"])
    #expect(t.line.executed.isEmpty)
    await t.finish()
}

@MainActor @Test(arguments:[1500, 3500])
func pausedInstructionStaysTogether(gap: Int) async throws {
    let t = Talk()
    try await t.start()
    try await t.say("Draft the comparison")
    t.clock.advance(.milliseconds(gap))
    try await t.drain()
    #expect(t.line.creates == 0)
    try await t.say(", but leave it unsent.")
    t.clock.advance(.milliseconds(4000 - gap))
    try await t.drain()
    #expect(t.line.creates == 0)
    t.clock.advance(.milliseconds(gap))
    try await t.until("handoff") { t.line.creates >= 1 }
    try await t.drain()
    #expect(t.line.creates == 1)
    #expect(t.line.messages.last?.hasSuffix("Draft the comparison, but leave it unsent.") == true)
    #expect(t.line.executed.isEmpty)
    await t.finish()
}

// The real capture waits for three 100 ms intervals on a still screen.
// Measure the outbound frame and request, including when the screen moves.
@MainActor @Test(arguments:["still","moving","moreWords","delegation","lateDelegation","typed","pause","stop"])
func speechHandoffSamplesDuringQuiet(route:String) async throws {
    let t = Talk()
    try await t.start()
    let clock = t.clock, line = t.line, start = clock.now
    var starts = [Duration]()
    t.settle = {
        starts.append(clock.now - start)
        if route == "lateDelegation" {
            // A suspended sampler can finish even after cancellation.
            try? await clock.sleep(until:clock.now + .milliseconds(400))
            return true
        }
        try await clock.sleep(until:clock.now + .milliseconds(300))
        if route == "moving" {
            try await clock.sleep(until:clock.now + .milliseconds(400))
            return false
        }
        return true
    }
    func advance(_ ms:Int) async throws {
        clock.advance(.milliseconds(ms))
        try await t.drain()
    }
    try await t.say("Draft a note")
    try await advance(3700)
    #expect(starts == [.milliseconds(3700)])
    try await advance(200)
    #expect(line.frames == 1 && line.creates == 0)
    switch route {
    case "delegation": t.delegate("service")
    case "moreWords": try await t.say(" but leave it unsent.")
    case "typed":
        t.settle = { true }
        try await t.loop.submit("Read the note instead.")
    case "pause": try t.brain.pause()
    case "stop": await t.finish()
    default: break
    }
    if route == "stop" {
        clock.advance(.seconds(5))
        #expect(line.frames == 1 && line.creates == 0)
        return
    }
    try await t.drain()
    try await advance(100)
    if route == "lateDelegation" {
        try await advance(50)
        t.delegate("service")
        try await t.drain()
    } else if route == "still" {
        #expect(line.frames == 2 && line.creates == 1)
    } else if route == "moving" {
        #expect(line.frames == 1 && line.creates == 0)
        try await advance(400)
        #expect(line.frames == 2 && line.creates == 1)
        #expect(line.rows.last(where: { $0["type"] as? String == "frame" })?["screen_changing"] as? Bool == true)
    } else if route == "moreWords" {
        #expect(line.frames == 1 && line.creates == 0)
        try await advance(3600)
        try await advance(300)
        #expect(line.messages.last?.hasSuffix("Draft a note but leave it unsent.") == true)
    }
    try await advance(4500)
    let fallback = ["still","moving","moreWords"].contains(route)
    #expect(line.count("voice_handoff") == (fallback ? 1 : 0))
    #expect(line.creates == (fallback || route == "typed" ? 1 : 0))
    #expect(line.executed.isEmpty)
    await t.finish()
}

// Use the production sampler with synthetic pixels. Observe the first
// response.create at a 50 ms resolution, including the delayed repaint.
@MainActor @Test(arguments:["still","lastMoment","earlyChange"])
func handoffFrameDeadline(screen:String) async throws {
    let t = Talk()
    try await t.start()
    let clock = t.clock, line = t.line, start = clock.now
    var samples = [Int]()
    t.settle = {
        var tracker = QuietFrames()
        while true {
            let ms = Int((clock.now - start) / .milliseconds(1))
            samples.append(ms)
            let changed = (screen == "lastMoment" && ms >= 4000) || (screen == "earlyChange" && ms >= 3800)
            if tracker.observe([changed ? 1 : 0]) { return true }
            try await clock.sleep(until:clock.now + tracker.cadence)
        }
    }
    try await t.say("Show the comparison.")
    try await t.voice("Okay.")
    clock.advance(.milliseconds(3700))
    try await t.drain()
    for _ in 1...14 {
        #expect(line.frames == 1)
        clock.advance(.milliseconds(50))
        try await t.drain()
        if line.creates > 0 { break }
    }
    let sent = Int((clock.now - start) / .milliseconds(1))
    let due = screen == "lastMoment" ? 4150 : screen == "earlyChange" ? 4300 : 4000
    #expect(sent == due)
    #expect(samples.first == 3700 && samples.last == sent)
    #expect(line.frames == 2 && line.creates == 1)
    #expect(line.messages.last?.hasSuffix("Show the comparison.") == true)
    let entry = try #require(line.rows.last { $0["type"] as? String == "voice_handoff" })
    #expect(entry["quiet_ms"] as? Int == 4000)
    #expect(entry["overlap_ms"] as? Int == (screen == "earlyChange" ? 0 : 300))
    #expect(entry["sampling_ms"] as? Int == (screen == "lastMoment" ? 450 : 300))
    await t.finish()
}

// Script the service, never the result. Check the recovered utterance on the wire
// and the card receiving each edit after renewal. The native layout has its own tests.
@MainActor @Test(arguments:["fallback", "delegated"])
func spokenCardChangeAfterRenewal(route: String) async throws {
    let t = Talk()
    let panel = TestCards()
    t.loop.scratchpad = panel.apply
    var cards: [ScratchpadCard] { panel.cards }
    try await t.start()
    defer { t.loop.stop() }
    func call(_ id: String, _ name: String, _ args: Object) async throws {
        let data = try JSONSerialization.data(withJSONObject:args)
        t.created(id)
        t.line.emit(["type":"response.output_item.done","response_id":id,
                     "item":["type":"function_call","name":name,"call_id":id,
                             "arguments":String(decoding:data,as:UTF8.self)]])
        t.line.emit(["type":"response.completed","response":["id":id]])
        try await t.until("card receipt") { t.line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == id } }
        let row = try #require(t.line.sent.compactMap { $0["item"] as? Object }.last { $0["call_id"] as? String == id })
        let wire = try #require((row["output"] as? [Object])?.first?["text"] as? String)
        let receipt = try #require(JSONSerialization.jsonObject(with:Data(wire.utf8)) as? Object)
        try #require(receipt["status"] as? String == "ok")
        try await t.answer("Updated")
    }
    try await t.loop.submit("Keep the criteria and recommendation on two separate cards")
    try await call("criteria","show_text",["op":"add","text":"Nonstop only"])
    try await t.loop.submit("Now add the recommendation")
    try await call("choice","show_text",["op":"add","text":"Morning flight"])
    try #require(cards.count == 2)
    let initial = cards
    try await t.drop()
    let metadata = try #require(t.line.sent.compactMap { ($0["item"] as? Object)?["content"] as? [Object] }
        .last { $0.last?["type"] as? String == "input_image" }?.first?["text"] as? String)
    let frame = try #require(JSONSerialization.jsonObject(with:Data(metadata.utf8)) as? Object)
    let visible = try #require(frame["pinned_cards"] as? [Object])
    #expect(Set(visible.compactMap { $0["id"] as? String }) == Set(initial.map(\.id)))
    #expect(!metadata.contains("Morning flight") && !metadata.contains("Nonstop only"))
    try await t.say("Change only the recommendation")
    t.clock.advance(.milliseconds(1500))
    try await t.say(" to the afternoon flight")
    let direct = route == "delegated"
    if direct { t.delegate("edit"); try await t.drain() }
    t.clock.advance(.seconds(4))
    try await t.drain()
    if !direct {
        try await t.until("full correction") { t.line.count("voice_handoff") == 1 }
        #expect(t.line.messages.last?.hasSuffix("Change only the recommendation to the afternoon flight") == true)
    }
    try await call("edit","show_text",["op":"replace","id":initial[1].id,"text":"Afternoon flight"])
    try await t.say("Move just that recommendation to the center")
    t.delegate("move")
    try await call("move","pinned_text",["op":"move","id":initial[1].id,"anchor":"center"])
    try #require(cards.count == 2)
    #expect(cards[0] == initial[0])
    #expect(cards[1] == ScratchpadCard(id:initial[1].id,text:"Afternoon flight",anchor:.center))
    try await t.say("Remove only the criteria")
    t.delegate("remove")
    try await call("remove","pinned_text",["op":"dismiss","id":initial[0].id])
    try await t.say("What remains?")
    t.delegate("r6")
    try await t.answer("Afternoon flight")
    t.clock.advance(.seconds(5))
    try await t.drain()
    #expect(t.answers.last == "Afternoon flight")
    #expect(cards.map(\.text) == ["Afternoon flight"] && panel.writes == 5)
    #expect(t.line.count("voice_handoff") == (direct ? 0 : 1))
    #expect(t.lines.allSatisfy { $0.executed.isEmpty })
    await t.finish()
}

// Examples of the argument shapes the model can produce.
// All other wordings are injected. Every proposal gets the five-second card, whatever the words, the
// authority, the task or the draft were. The user stops the mistaken ones, and the rest go out once.
@MainActor @Test(arguments:[
    "short","revision","olive","polite","quotedBody","readGap","renewAfterEdit",
    "question","negation","withdraw","redirect","reportedSpeech","unclear",
    "readGapNegation","readGapQuestion","readGapFragment","readGapPositiveFragment",
    "noActionQuote","decline","newSpeech","changedTitle","changedBody",
    "duringReview","wrongRecipient","correctConflict","correctUnclear",
    "speechDuringCheck","editDuringCheck","focusDuringCheck","doneThenSend","waitThenSend","cancelledTask","revisedTask"
])
func draftAuthorityAtReview(route:String) async throws {
    final class Mailbox: EventPoster {
        var title = "Trip", body = "", downs = 0, ups = 0, receipts = [String]()
        func post(_ event:OSEvent) throws {
            if event.kind == .mouseDown { downs += 1 }
            if event.kind == .mouseUp {
                ups += 1
                if event.x == 80 && event.y == 80 { receipts.append(title + "|" + body) }
            }
        }
    }
    let box = Mailbox(), t = Talk(poster:box)
    let win = AXUIElementCreateApplication(1111)
    t.loop.describeConfirmation = true
    t.loop.activeWindow = { win }
    try await t.start()
    let olive = route == "olive"
    let title = olive ? "Find the best olive oil" : "Trip"
    let text = olive ? "Compare the salad oil with the other recommendation." :
        (route == "quotedBody" ? "Explain the example “Do not send it” in the PDF." :
        "Compare only Oakland nonstop flights.\n\nShow one connection separately.")
    let opening = olive ? "Open Codex and ask the Find the best olive oil chat to compare these oils." :
        "Draft the revised comparison in Codex. Leave it unsent."
    try await t.say(opening)
    t.delegate("prepare")
    try await t.look("prepare")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let map = Mapping(shotW:100,shotH:100,display:screen)
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1111},
                            appName:{"ChatGPT"})
    if ["doneThenSend","waitThenSend","cancelledTask","revisedTask"].contains(route) {
        try await t.create("Prepare the draft")
    }
    let field = AXUIElementCreateApplication(2222)
    func editor(_ name:String) -> DesktopSafety.EditorIdentity {
        .init(field:field,window:win,title:name,document:name)
    }
    var readable = true
    bridge.assistantComposer = { _ in
        readable ? .init(destination:"Codex",text:box.body,assistant:true,editor:editor(box.title)) : nil
    }
    box.title = title
    box.body = text
    let paste = Act(frameID:"paste",commands:[.type(text)])
    try #require(t.loop.guardEffect(paste,approved:false) == nil)
    t.loop.effectFinished(BatchResult([.ok]))
    let words = [
        "revision":"Okay, send the message to Codex", "polite":"Please send it now",
        "quotedBody":"Please pass that along.", "question":"Did you send it?",
        "negation":"Do not send it", "withdraw":"Send it. Wait, cancel that.",
        "redirect":"Hold this one. Send it to the other conversation instead.",
        "reportedSpeech":"The note says send it. What does that mean?",
        "unclear":"What about the other one?", "readGapNegation":"Do not send it",
        "readGapQuestion":"Did you send it?", "readGapFragment":"Do not send it",
        "readGapPositiveFragment":"Please send it now", "correctConflict":"Send it. Wait, cancel that.",
        "correctUnclear":"Did you send it?"
    ][route] ?? (olive ? opening : "Send it")
    // Model interpretation is scripted. A wrong ordinary proposal remains
    // visible to the user, who cancels it before any activation.
    let mistaken = ["question","negation","withdraw","redirect","reportedSpeech","unclear","wrongRecipient","correctConflict",
                    "correctUnclear","readGapNegation","readGapQuestion","readGapFragment"].contains(route)
    let send = !mistaken && route != "decline"
    func proposal(_ frame:String, action:String?, recipient:String = "Codex") throws -> String {
        var intent:Object = ["authority":route == "correctConflict" ? "conflict" :
                            ["correctUnclear","unclear"].contains(route) ? "unclear" : "ordinary",
                            "kind":route.hasPrefix("readGap") && send && frame != "blind" ? "repeat" : "assistant","recipient":recipient,"window_only":false]
        if let action { intent["action"] = action }
        var call:Object = ["commands":[["do":"click","x":80,"y":80] as Object],
                           "frame_id":frame,"review":"routine_send","send":intent]
        if route != "revision" && route != "polite" { call["review_seconds"] = 5 }
        return String(decoding:try JSONSerialization.data(withJSONObject:call),as:UTF8.self)
    }
    if route.hasPrefix("readGap") {
        // The model proposes sending during a draft-only turn. Even with no
        // readable preview, the user can cancel this mistaken proposal.
        // The later speech must have its own decision and countdown.
        bridge.record(id:"blind",mapping:map)
        readable = false
        let before = try proposal("blind",action:"send")
        var earlyPanels = [Bool]()
        let cancelled = await t.loop.review(before,bridge:bridge,denyRisky:false) { _ in
            earlyPanels.append(t.loop.timedReview)
            #expect(t.loop.reviewSeconds == 5 && box.downs == 0)
            t.loop.reviewSource = "button"
            return false
        }
        try #require(cancelled == .declined && earlyPanels == [true])
        #expect(box.downs == 0 && box.receipts.isEmpty)
        readable = true
        try await t.stopHeard()
    }
    if route == "cancelledTask" { try await t.tasks(["op":"cancel","id":"t1"]) }
    if route == "revisedTask" { try await t.tasks(["op":"revise","id":"t1","goal":"Use a different itinerary"]) }
    if route == "doneThenSend" { try await t.tasks(["op":"done","id":"t1","result":"Prepared the draft"]) }
    if route == "waitThenSend" { try await t.tasks(["op":"wait","id":"t1","condition":"User decision"]) }
    if !olive {
        if route.hasPrefix("readGap") { t.clock.advance(.seconds(3)) }
        else { try await t.answer("Ready and unsent.") }
        if route == "renewAfterEdit" { try await t.drop() }
        try await t.say(words)
        t.delegate("release")
        try await t.look("release")
    }
    if route == "changedTitle" { box.title = "Other" }
    if route == "changedBody" { box.body += " edited" }
    let frame = "f_\(t.line.frames)"
    bridge.record(id:frame,mapping:map)
    let fragment = ["polite","readGapFragment","readGapPositiveFragment"].contains(route)
    let quote = route == "polite" ? "send" : fragment ? "send it" : route == "revision" ? "send the message" : words
    let raw = try proposal(frame,action:olive || route == "noActionQuote" ? nil : quote,
                           recipient:route == "wrongRecipient" ? "Other" : "Codex")
    var reviews = [Bool](), verdicts = [ToolBridge.Review]()
    t.decide = { [unowned t] call in
        let result = await t.loop.review(call,bridge:bridge,denyRisky:false) { _ in
            let timed = t.loop.timedReview
            reviews.append(timed)
            #expect(box.downs == 0 && box.receipts.isEmpty)
            #expect(timed && t.loop.reviewSeconds == 5)
            if mistaken {
                t.loop.reviewSource = "button"
                return false
            }
            if route == "speechDuringCheck" {
                t.line.emit(["type":"session.input_audio_buffer.speech_started","event_id":"beforeWords"])
                do { try await t.drain() } catch { Issue.record(error) }
            }
            if route == "editDuringCheck" { box.body += " user changed this" }
            if route == "focusDuringCheck" {
                let other = AXUIElementCreateApplication(5555)
                t.loop.activeWindow = { other }
            }
            if route == "decline" {
                t.loop.reviewSource = "button"
                return false
            }
            if route == "duringReview" { box.body += " edited" }
            if route == "newSpeech" {
                // Inject the speech start before there are any transcript words.
                t.line.emit(["type":"session.speech_started","event_id":"late"])
                do { try await t.drain() } catch { Issue.record(error) }
            }
            if timed {
                t.clock.advance(.seconds(5))
                #expect(box.downs == 0)
            }
            t.loop.reviewSource = timed ? "countdown" : "button"
            // Force a stale positive result after edits or a new speech start.
            return true
        }
        verdicts.append(result)
        return result
    }
    t.dispatch = { act,approved in
        #expect(approved && reviews.count == 1)
        #expect(t.loop.guardEffect(act,approved:approved) == nil)
        let ran = await bridge.run(act,confirmed:approved)
        t.loop.effectFinished(ran)
        return ran
    }
    // Sound or words during the card end nothing.
    try await t.review("current",arguments:raw)
    try await t.until("review returns") { !verdicts.isEmpty }
    try await t.until("act result") {
        t.line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == "current" }
    }
    print("AUTHORITY \(route) reviews=\(reviews) verdict=\(verdicts) downs=\(box.downs) receipts=\(box.receipts.count)")
    if send {
        #expect(reviews == [true] && verdicts == [.approved])
        if box.receipts.count == 1 {
            let next = "f_\(t.line.frames)"
            bridge.record(id:next,mapping:map)
            let again = raw.replacingOccurrences(of:frame,with:next)
            let duplicate = await t.loop.review(again,bridge:bridge,denyRisky:false) { label in
                // A draft edited under the first card is another text now.
                #expect(label.contains("already posted") == !["duringReview","editDuringCheck"].contains(route))
                t.loop.reviewSource = "button"
                return false
            }
            #expect(duplicate == .declined && box.downs == 1)
            try await t.answer("Submitted.")
            try await t.say("Did you send it?")
            t.delegate("status")
            try await t.look("status")
            try await t.answer("One message.")
            #expect(t.answers.last == "One message.")
        }
    } else {
        #expect(reviews == [true] && verdicts == [.declined] && t.brain.refusedCurrent)
    }
    #expect(box.downs == (send ? 1 : 0))
    #expect(box.ups == box.downs)
    // What goes out is what the field held at the press.
    let added = ["changedBody":" edited","editDuringCheck":" user changed this","duringReview":" edited"][route] ?? ""
    #expect(box.receipts == (send ? [(route == "changedTitle" ? "Other" : title) + "|" + text + added] : []))
    await t.finish()
}

// Unacknowledged browser work, a Codex draft in any state, and a real review + dispatch. The first
// proposal gets its card. A manual rescue or second request fails the test.
@MainActor @Test(arguments:["renewed","openApp","newWindow","partial","clean","followUp",
                            "followUpText","followUpThread","followUpWithdrawal","decline","cancel",
                            "wrongThread","changedDuring","scope","unverified","possibleSubmit","shortcutRisk",
                            "followUpNegation","followUpQuestion","followUpCorrection","followUpParaphrase","followUpRead",
                            "followUpNegationMisclassified","followUpQuestionMisclassified","followUpCorrectionMisclassified",
                            "recoveredChangedBody","recoveredChangedThread"])
func codexReviewAfterUnrelatedRenewal(route: String) async throws {
    final class Receiver: EventPoster {
        var clicks = 0
        func post(_ event: OSEvent) throws {
            if event.kind == .mouseDown { clicks += 1 }
        }
    }
    let sink = Receiver(), window = AXUIElementCreateApplication(1111)
    let t = Talk(poster:sink)
    t.loop.describeConfirmation = true
    t.loop.activeWindow = { window }
    try await t.start()
    try await t.say("Open Codex and send the itinerary for a one-page PDF")
    t.delegate("earlier")
    try await t.look("earlier")
    try await t.answer("Which conversation?")
    // Only the browser observer has proved these effects were local.
    let chrome: pid_t = 3333
    if ["openApp","renewed"].contains(route) {
        let open = Act(frameID:"launch",commands:[.openApp("Google Chrome")])
        try #require(t.loop.guardEffect(open,approved:false) == nil)
        t.loop.effectFinished(BatchResult([route == "renewed" ? .interrupted : .ok]))
    }
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    if !["clean","openApp","partial","possibleSubmit"].contains(route) {
        let browser = ToolBridge(executor:TandemInput.Executor(testSink:Receiver()),layout:{ [screen] },
                                 front:{ chrome },targetAt:{ _ in
            var hit = ClickTarget(app:"Browser",window:"Search",role:"AXGroup",label:"",windowID:1)
            hit.ownerPID = chrome
            return hit
        },sendLike:{ _ in false })
        browser.record(id:"browser",mapping:Mapping(shotW:100,shotH:100,display:screen))
        var actions = [Command.key(route == "shortcutRisk" ? ["cmd","shift","d"] : ["cmd","n"])]
        if route == "renewed" { actions.append(.click(x:10,y:10,button:.left,count:1)) }
        for command in actions {
            let prior = Act(frameID:"browser",commands:[command])
            try #require(t.loop.guardEffect(prior,approved:false) == nil)
            let result = await browser.run(prior)
            try #require(result.results == [.ok])
            t.loop.effectFinished(result)
        }
    }
    if ["partial","renewed"].contains(route) {
        let search = Act(frameID:"search",commands:[.type(String(repeating:"x",count:64)),.key(["return"])])
        try #require(t.loop.guardEffect(search,approved:false) == nil)
        var partial = BatchResult([.interrupted,.interrupted])
        partial.posted_characters = 43
        t.loop.effectFinished(partial)
    }
    if route == "possibleSubmit" {
        let earlier = #"{"frame_id":"earlier","review":"routine_send","send":{"kind":"assistant","authority":"ordinary","recipient":"Codex","action":"send","window_only":false},"commands":[{"do":"click","x":15,"y":25}]}"#
        let act = try JSONDecoder().decode(Act.self,from:Data(earlier.utf8))
        try #require(t.loop.guardEffect(act,approved:true) == nil)
        t.loop.effectFinished(BatchResult([.ok]))
    }
    try await t.drop()
    try #require((t.loop.ledger.uncertainNote() != nil) == (route != "clean"))
    let followUp = route.hasPrefix("followUp")
    try await t.say(followUp ? "Draft the request in Codex and leave it there." : "Codex new chat, paste the itinerary for a one-page PDF")
    t.delegate("new")
    try await t.look("new")
    _ = try await t.create("Prepare the itinerary request in a new Codex chat")
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{ [screen] },front:{1111},
                            appName:{"ChatGPT"})
    let text = "Make a one-page itinerary from these options.\n\n" + String(repeating:"Daytime nonstop, one traveler. ",count:24)
    let editor = DesktopSafety.EditorIdentity(field:AXUIElementCreateApplication(2222),window:window,
                                              title:"New chat",document:"thread-1")
    let paste = Act(frameID:"paste",commands:[.click(x:5,y:15,button:.left,count:1),.type(text)])
    try #require(t.loop.guardEffect(paste,approved:false) == nil)
    t.loop.effectFinished(BatchResult([.ok,.ok]))
    var draft = text
    var target = route == "wrongThread" ? DesktopSafety.EditorIdentity(
        field:editor.field,window:window,title:"Other",document:"thread-2") : editor
    var reads = 0
    var hidden = route == "recoveredChangedBody" || route == "recoveredChangedThread"
    bridge.assistantComposer = { _ in
        reads += 1
        // The optional preview is absent on the first frame, or throughout.
        if hidden || route == "unverified" || (route == "followUpRead" && reads == 1) { return nil }
        return .init(destination:"Codex",text:draft,assistant:true,editor:target)
    }
    if route == "scope" {
        let other = AXUIElementCreateApplication(4444)
        t.loop.activeWindow = { other }
    }
    let mistaken = route.hasSuffix("Misclassified")
    let wording = mistaken ? String(route.dropLast("Misclassified".count)) : route
    let fragment = ["followUpNegation":"Do not send it","followUpQuestion":"Did you send it?",
                    "followUpCorrection":"Send it. Wait, cancel that."][wording]
    var reviews = [Bool](), outcomes = [ToolBridge.Review]()
    t.decide = { [unowned t] proposal in
        let verdict = await t.loop.review(proposal,bridge:bridge,denyRisky:false) { _ in
            reviews.append(t.loop.timedReview)
            #expect(sink.clicks == 0)
            #expect(t.loop.timedReview && t.loop.reviewSeconds == 5)
            if mistaken || route == "decline" || route == "cancel" {
                t.loop.reviewSource = route == "decline" ? "button" : "escape"
                return false
            }
            t.clock.advance(.seconds(5))
            #expect(sink.clicks == 0)
            t.loop.reviewSource = "countdown"
            if route == "changedDuring" || route == "recoveredChangedBody" { draft += " changed" }
            if route == "recoveredChangedThread" {
                target = .init(field:editor.field,window:window,title:"Different thread",document:"thread-2")
            }
            hidden = false
            return true
        }
        outcomes.append(verdict)
        return verdict
    }
    t.dispatch = { act, approved in
        #expect(approved && reviews.count == 1)
        return await bridge.run(act,confirmed:approved)
    }
    let words = route == "followUpParaphrase" ? "Please go ahead with that now." :
        route == "followUpWithdrawal" ? "Send it. Wait, cancel that." : fragment ?? "Send it"
    let authority = switch route {
    case "followUpQuestion": "unclear"
    case "followUpWithdrawal","followUpNegation","followUpCorrection": "conflict"
    default: "ordinary"
    }
    if followUp {
        try await t.answer("The draft is ready.")
        if route == "followUpText" { draft += " user edit" }
        if route == "followUpThread" {
            target = .init(field:editor.field,window:window,title:"Other",document:"thread-2")
        }
    }
    if followUp {
        try await t.say(words)
        t.delegate("spoken")
        try await t.look("spoken")
    }
    let frame = "f_\(t.line.frames)"
    bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:screen))
    let call = #"{"frame_id":"\#(frame)","commands":[{"do":"click","x":80,"y":80}],"review":"routine_send","review_seconds":5,"send":{"kind":"assistant","recipient":"Codex","authority":"\#(authority)","window_only":\#(route == "scope"),"action":"\#(followUp && fragment == nil ? words : "Send it")"}}"#
    try await t.review("attempt",arguments:call)
    try await t.until("result") { t.line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == "attempt" } }
    // The first proposal gets its card. The user stops the mistaken ones, and everything else goes out once.
    let stopped = mistaken || route == "decline" || route == "cancel"
    try #require(outcomes == [stopped ? .declined : .approved] && reviews == [true])
    #expect(sink.clicks == (stopped ? 0 : 1) && t.brain.refusedCurrent == stopped)
    print("RENEWAL route=\(route) outcomes=\(outcomes) timed=\(reviews) clicks=\(sink.clicks)")
    if !stopped {
        try await t.answer("Sent.")
        try await t.say("Which city?")
        t.delegate("next")
        try await t.look("next")
        try await t.answer("Portland")
        #expect(t.answers.last == "Portland" && sink.clicks == 1)
    }
    await t.finish()
}

// Two prepared assistant drafts. Choosing between them is the model's job. Its proposal gets the
// card, which shows the draft in front, and exactly that draft goes out.
@MainActor @Test(arguments:["bareFirst","bareLast","namedFirst","namedLast","misdirected","reconnected","sameTitle","titleRecipient","opaqueTag"])
func twoDraftAgreementCannotChoose(route:String) async throws {
    final class Inbox:EventPoster {
        var target = "", downs = 0, received = [String]()
        func post(_ event:OSEvent) throws {
            if event.kind == .mouseDown { downs += 1 }
            if event.kind == .mouseUp && event.x == 80 && event.y == 80 { received.append(target) }
        }
    }
    let inbox = Inbox(), t = Talk(poster:inbox), window = AXUIElementCreateApplication(1122)
    t.loop.describeConfirmation = true
    t.loop.activeWindow = { window }
    try await t.start()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1122},
                            appName:{"ChatGPT"})
    let names = ["Lake itinerary",route == "sameTitle" ? "Lake itinerary" : "Forest itinerary"]
    let bodies = ["Schedule the lake visit.","Compare the forest routes."]
    let editors = names.enumerated().map { n,name in
        DesktopSafety.EditorIdentity(field:AXUIElementCreateApplication(pid_t(3200+n)),
                                     window:window,title:name,document:"chat-\(n)")
    }
    try await t.say("Prepare two separate drafts for Codex. Keep both until I choose one.")
    t.delegate("prepare")
    try await t.look("prepare")
    try await t.answer("Both drafts are ready.")
    if route == "reconnected" { try await t.drop() }
    let index = ["bareLast","namedLast","misdirected"].contains(route) ? 1 : 0
    let named = route == "titleRecipient" || route == "namedFirst" || route == "namedLast"
    let words = named || route == "misdirected" || route == "sameTitle" ?
        "Send the draft in " + names[route == "misdirected" ? 0 : index] : "Send it."
    try await t.say(words)
    t.delegate("send")
    try await t.look("send")
    inbox.target = "chat-\(index)|" + bodies[index]
    bridge.assistantComposer = { _ in
        route == "opaqueTag" ? nil : .init(destination:"Codex",text:bodies[index],assistant:true,editor:editors[index])
    }
    let frame = "f_\(t.line.frames)"
    bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:screen))
    var raw = #"{"frame_id":"\#(frame)","commands":[{"do":"click","x":80,"y":80}],"review":"routine_send","review_seconds":5,"send":{"kind":"assistant","recipient":"Codex","authority":"ordinary","window_only":false,"action":"Send"}}"#
    if route == "titleRecipient" { raw = raw.replacingOccurrences(of:"Codex",with:names[index]) }
    if route == "opaqueTag" {
        raw = #"{"frame_id":"\#(frame)","commands":[{"do":"click","x":80,"y":80}],"review":"routine_send"}"#
    }
    var shown = [Bool](), decisions = [ToolBridge.Review]()
    t.decide = { [unowned t] call in
        let verdict = await t.loop.review(call,bridge:bridge,denyRisky:false) { label in
            if route != "opaqueTag" { #expect(label.contains(bodies[index])) }
            shown.append(t.loop.timedReview)
            #expect(inbox.downs == 0)
            #expect(t.loop.timedReview && t.loop.reviewSeconds == 5)
            t.clock.advance(.seconds(5))
            t.loop.reviewSource = "countdown"
            return true
        }
        decisions.append(verdict)
        return verdict
    }
    t.dispatch = { act,approved in
        #expect(approved)
        return await bridge.run(act,confirmed:approved)
    }
    try await t.review("choice",arguments:raw)
    try await t.until("choice result") { t.line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == "choice" } }
    print("SELECTION \(route) reviews=\(shown) verdict=\(decisions) downs=\(inbox.downs) receipts=\(inbox.received.count)")
    #expect(decisions == [.approved] && shown == [true])
    #expect(inbox.downs == 1 && inbox.received == ["chat-\(index)|" + bodies[index]])
    await t.finish()
}

// Speech continued while the previous reply was in flight.
// The service then delegated a card operation without another desktop frame.
@MainActor @Test(arguments:["status","dismiss","missing","failedTask","failedAction","failedReview","moving"])
func delegatedCardResultAfterAnswer(route: String) async throws {
    let t = Talk(), panel = TestCards()
    t.loop.scratchpad = panel.apply
    try await t.start()
    defer { t.loop.stop() }
    let line = t.line
    func call(_ id:String,_ name:String,_ args:String) async throws -> Object {
        t.created(id)
        line.emit(["type":"response.output_item.done","response_id":id,
                   "item":["type":"function_call","name":name,"call_id":id,"arguments":args]])
        line.emit(["type":"response.completed","response":["id":id]])
        func output() -> Object? { line.sent.compactMap { $0["item"] as? Object }.last { $0["call_id"] as? String == id } }
        try await t.until("result of "+id) { output() != nil }
        try await t.drain()
        let text = try #require((output()?["output"] as? [Object])?.first?["text"] as? String)
        return try #require(JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object)
    }
    try await t.say("Keep the criteria in the center.")
    t.delegate("first")
    let created = try await call("first","show_text",#"{"text":"Nonstop","anchor":"center"}"#)
    try #require(created["id"] as? String == "c1")
    try await t.say(route == "dismiss" ? " Close that card." : " Is it centered?")
    try await t.answer("Pinned.")
    let frames = line.frames
    t.delegate("next")
    let status = try await call("next","pinned_text",#"{"op":"status"}"#)
    try #require(status["displayed"] as? Bool == true && line.frames == frames)
    switch route {
    case "missing","failedTask":
        let task = route == "failedTask"
        let failed = try await call("bad", task ? "tasks" : "pinned_text",
            task ? #"{"op":"done","id":"missing","result":"Done"}"# : #"{"op":"dismiss","id":"missing"}"#)
        #expect(failed["status"] as? String != "ok")
    case "failedAction","failedReview","moving":
        t.settle = { route != "moving" }
        t.dispatch = { _,_ in BatchResult([route == "moving" ? .ok : .failed]) }
        if route == "failedReview" { t.allow = true; try await t.review("action") }
        else { try await t.plain("action") }
        try #require(line.executed.count == 1)
    default: break
    }
    let dismiss = route == "dismiss"
    let receipt = try await call("inspect","pinned_text",
        dismiss ? #"{"op":"dismiss","id":"c1"}"# : #"{"op":"status","id":"c1"}"#)
    #expect(receipt["status"] as? String == "ok")
    #expect(panel.cards.isEmpty == dismiss)
    let answer = dismiss ? "The card is closed." : "The card is centered."
    let before = line.creates
    t.created("report")
    line.emit(["type":"response.output_text.done","response_id":"report","text":answer])
    line.emit(["type":"response.completed","response":["id":"report"]])
    try await t.until("answer") { t.answers.count == 2 }
    try await t.drain()
    if route == "moving" {
        #expect(t.answers == ["Pinned.",answer])
        #expect(line.count("completion_rejected") == 0 && line.creates == before)
        #expect(line.executed.count == 1 && line.frames > frames)
    } else if route == "status" || dismiss {
        #expect(t.answers == ["Pinned.",answer])
        #expect(line.count("completion_rejected") == 0 && line.creates == before)
        #expect(line.executed.isEmpty && line.frames == frames)
        try await t.loop.submit("What is twice three?")
        try await t.answer("Six.")
        #expect(t.answers.last == "Six.")
    } else {
        // The result told the model what failed. Its answer stands and nothing is asked again.
        #expect(t.answers == ["Pinned.",answer])
        #expect(line.count("completion_rejected") == 0 && line.creates == before)
    }
    await t.finish()
}

// A second editor can have a different unsent draft. Which one the user means is the model's call.
// The card shows the draft in front, also one that Tandem did not see being written.
@MainActor @Test(arguments:["first","last","ambiguous","paraphrase","other","revised","unrelated","older",
                            "bareLast","genericTitle","bothNamed","otherNamed","sameTitle"])
func preparedDraftSelection(route:String) async throws {
    let t = Talk(), window = AXUIElementCreateApplication(1122)
    t.loop.describeConfirmation = true
    t.loop.activeWindow = { window }
    try await t.start()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1122},
                            appName:{"ChatGPT"})
    var titles = ["First conversation","Second conversation","Other conversation"]
    if route == "sameTitle" { titles[1] = titles[0] }
    if route == "genericTitle" { titles[0] = "Codex" }
    let editors = titles.enumerated().map { n,title in
        DesktopSafety.EditorIdentity(field:AXUIElementCreateApplication(pid_t(2200+n)),
                                     window:window,title:title,document:"chat-\(n)")
    }
    try await t.say("Prepare two separate comparison drafts. Wait before sending.")
    t.delegate("prepare")
    try await t.look("prepare")
    var bodies = ["Original itinerary","Other itinerary","Unrelated text"]
    if route == "revised" {
        bodies[0] = "Updated itinerary"
    }
    try await t.answer("Drafts are ready.")
    if route == "unrelated" || route == "older" {
        try await t.say("Check the research page.")
        t.delegate("different")
        try await t.look("different")
        try await t.answer("Checked.")
        try await t.drop()
    }
    let index = route == "last" || route == "bareLast" ? 1 : route == "other" ? 2 : 0
    let words = switch route {
    case "ambiguous", "bareLast": "Send it."
    case "paraphrase": "Please go ahead with the draft in " + titles[index]
    case "bothNamed": "Send the draft in First conversation or Second conversation."
    case "otherNamed": "Send the draft in Second conversation."
    default: "Send the draft in " + titles[index]
    }
    try await t.say(words)
    t.delegate("send")
    try await t.look("send")
    bridge.assistantComposer = { _ in
        .init(destination:"Codex",text:route == "older" ? "Replaced manually" : bodies[index],
              assistant:true,editor:editors[index])
    }
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let call = #"{"frame_id":"f","commands":[{"do":"click","x":80,"y":80}],"review":"routine_send","send":{"kind":"assistant","recipient":"Codex","authority":"ordinary","window_only":false,"action":"Send"}}"#
    var reviews = [Bool]()
    let result = await t.loop.review(call,bridge:bridge,denyRisky:false) { label in
        #expect(label.contains(route == "older" ? "Replaced manually" : bodies[index]))
        reviews.append(t.loop.timedReview)
        #expect(t.loop.timedReview && t.loop.reviewSeconds == 5)
        t.clock.advance(.seconds(5))
        t.loop.reviewSource = "countdown"
        return true
    }
    #expect(result == .approved && reviews == [true])
    await t.finish()
}

// A primary proposal controls routine review. The user can cancel before activation.
@MainActor @Test(arguments:["send","paraphrase","cancel","conflict","unclear"])
func verifiedSpeechCountdown(_ choice:String) async throws {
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
    var panels = [Bool](), results = [ToolBridge.Review]()
    let authority = ["conflict","unclear"].contains(choice) ? choice : "ordinary"
    t.decide = { [unowned t] call in
        let result = await t.loop.review(call,bridge:bridge,denyRisky:false) { label in
            if t.loop.timedReview { #expect(t.loop.reviewSeconds == 5) }
            panels.append(t.loop.timedReview)
            #expect(label.hasPrefix("Send to Robin\n") && label.hasSuffix("\n" + sink.draft))
            #expect(label.contains("Message Robin"))
            #expect(sink.receipts.isEmpty)
            #expect(t.loop.timedReview && t.loop.reviewSeconds == 5)
            if choice == "cancel" { t.loop.reviewSource = "button"; return false }
            t.clock.advance(.seconds(5))
            #expect(sink.receipts.isEmpty)
            t.loop.reviewSource = "countdown"
            return true
        }
        results.append(result)
        return result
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
        let call = #"{"frame_id":"\#(frame)","commands":[{"do":"click","x":\#(x),"y":\#(y)}],"review":"routine_send","send":{"kind":"message","action":"send","authority":"\#(authority)","recipient":"Robin","window_only":\#(id == "first"),"body":"\#(body)"}}"#
        try await t.review(id+"-submit",arguments:call)
        try await t.until("result of "+id) { t.line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == id+"-submit" } }
    }
    let first = "please prepare muffin PDF"
    let words = switch choice {
    case "paraphrase": "Would you pass that on to Robin?"
    case "conflict": "Send Robin the message. No, wait."
    case "unclear": "Did that go to Robin?"
    default: "In this window only, send Robin the message please prepare muffin PDF"
    }
    try await send("first",words,first,x:2893,y:1887)
    print("SPOKEN", choice, "panels", panels, "results", results, "receipts", sink.receipts.count)
    // How the model read the user's words changes nothing: a proposal gets its card, and the user can stop it.
    let accepted = choice != "cancel"
    #expect(panels == [true])
    #expect(sink.receipts == (accepted ? [first] : []))
    #expect(sink.draft == (accepted ? "" : first))
    if choice == "cancel" { #expect(results == [.declined] && t.brain.refusedCurrent) }
    if accepted { #expect(results == [.approved]) }
    await t.finish()
    #expect(t.reviewExecutor.heldCount == 0)
}

// The previous tool returned, but its answer has not finished.
// A voice acknowledgement does not execute the newer request.
@MainActor @Test(arguments:["card","task","reconnect","interrupted","native","replacement","quiet"])
func contextUnservedAfterTool(route:String) async throws {
    let t = Talk(), panel = TestCards()
    t.loop.scratchpad = panel.apply
    try await t.start()
    defer { t.loop.stop() }
    let card = !["task","reconnect","interrupted"].contains(route)
    try await t.say(card ? "Pin the shortlist." : "Compare the flights.")
    t.delegate("first")
    let line = t.line
    if card {
        t.created("first")
        line.emit(["type":"response.output_item.done","response_id":"first",
                   "item":["type":"function_call","name":"show_text","call_id":"pin","arguments":#"{"text":"Nonstop"}"#]])
        line.emit(["type":"response.completed","response":["id":"first"]])
        try await t.until("one card") { line.creates == 1 && panel.writes == 1 }
    } else {
        try await t.create("Compare flights",in:"first")
        if route == "interrupted" { try await t.plain("inspect") }
        else { try await t.tasks(["op":"done","id":"t1","result":"Compared"]) }
    }
    try await t.drain()
    t.created("closing")
    let words = card ? "Move the note to the center." : "Look up the same flights in Safari too."
    if route != "quiet" {
        try await t.say(" " + String(words.prefix(8)), String(words.dropFirst(8)))
        try await t.voice("Sure.")
    }
    line.emit(["type":"response.output_text.done","response_id":"closing","text":"Earlier result"])
    line.emit(["type":"response.completed","response":["id":"closing"]])
    try await t.drain()
    #expect(line.count("completion_rejected") == 0)
    if route == "native" { t.delegate("fresh"); try await t.drain() }
    if route == "replacement" { try await t.loop.submit("Read the document instead.") }
    let fallback = ["card","task","reconnect","interrupted"].contains(route)
    if fallback { #expect(!t.brain.settled) }
    if route == "reconnect" || route == "interrupted" {
        line.close()
        try await t.until("gap") { t.log.count("connection_ended") == 1 }
        t.clock.advance(.seconds(1))
        try await t.until("replacement") { t.lines.count == 2 }
        t.line.emit(["type":"session.started"])
        try await t.until("fresh frame") { t.line.frames == 1 && !t.loop.reconnecting }
        try await t.drain()
    }
    t.clock.advance(.seconds(4))
    try await t.drain()
    let current = t.line
    #expect(t.lines.map { $0.count("voice_handoff") }.reduce(0,+) == (fallback ? 1 : 0))
    if route == "reconnect" || route == "interrupted" {
        // The new connection reads the words at the end of its history. One message points at them.
        #expect(t.seeds.last?.last?.hasSuffix(words) == true)
        #expect(current.messages.last?.contains("The latest request above was said aloud.") == true)
    } else if fallback { #expect(current.messages.last?.hasSuffix(words) == true) }
    if fallback || route == "native" {
        t.created("fresh")
        let args = card ? #"{"op":"move","id":"c1","anchor":"center"}"# :
            #"{"frame_id":"f_\#(current.frames)","commands":[{"do":"open_app","name":"Safari"}]}"#
        current.emit(["type":"response.output_item.done","response_id":"fresh",
                      "item":["type":"function_call","name":card ? "pinned_text" : "act","call_id":"fresh","arguments":args]])
        current.emit(["type":"response.completed","response":["id":"fresh"]])
        try await t.drain()
        if card { #expect(panel.cards.first?.anchor == .center && panel.writes == 2) }
        else { #expect(current.executed.count == 1) }
        try await t.answer("Checked.")
    } else if route == "replacement" { try await t.answer("Document.") }
    t.clock.advance(.seconds(6))
    try await t.drain()
    #expect(t.lines.map { $0.count("voice_handoff") }.reduce(0,+) == (fallback ? 1 : 0))
    try await t.loop.submit("Which day?")
    try await t.answer("Friday.")
    #expect(t.answers.last == "Friday.")
    await t.finish()
}

// #17. The recipient belongs to the compose surface and need not be part of
// the focused field's label. A simulated recipient records the physical event.
@MainActor @Test(arguments:["body","shortcut","formatted","formattedCancel","formattedPayment","localized","custom","attachment","assistant",
                            "return","keyboard","chat","cancel","changed","partialTag","lateValue","lateLabel","localButton","tagOnly","shortcutKey",
                            "payment","delete","conflict","unclear","consequential","withoutReview"])
func crossSurfaceSendAfterDraft(_ route:String) async throws {
    final class Receiver: EventPoster {
        var to = "Robin", body = "", file = "", label = "Send"
        var late = false
        var receipts = [[String]]()
        func post(_ e:OSEvent) throws {
            if e.kind == .keyDown, let text = e.text { body += text }
            let click = e.kind == .mouseUp && e.x == 80 && e.y == 80
            if click || (e.kind == .keyDown && e.key == "return") {
                receipts.append([to,body,file])
            }
        }
    }
    let sink = Receiver(), window = AXUIElementCreateApplication(1111)
    let t = Talk(poster:sink)
    t.loop.activeWindow = { window }
    t.loop.describeConfirmation = true
    var panels = [Int](), dispatches = 0
    let chat = route == "chat" || route == "keyboard"
    let formatted = ["formatted","formattedCancel","formattedPayment"].contains(route)
    let assistant = route == "assistant", attachment = route == "attachment" || formatted
    let keyboard = route == "return" || route == "keyboard" || route == "shortcutKey"
    let app = assistant ? "Codex" : chat ? "Chat" : route == "custom" ? "Workspace" : "Mail"
    if assistant { sink.to = app }
    if route == "shortcut" { sink.label = "Send (⌘Enter)" }
    // Accelerator labels may contain Unicode directional formatting.
    if formatted {
        let action = route == "formattedPayment" ? "Send money" : "Send"
        sink.label = action + " \u{202A}(⌘Enter)\u{202C}"
    }
    let cancel = route == "cancel" || route == "formattedCancel"
    let untagged = ["conflict","unclear","consequential","withoutReview"].contains(route)
    if route == "localized" || untagged { sink.label = "Enviar" }
    if route == "payment" { sink.label = "Send money" }
    if route == "delete" { sink.label = "Send and delete" }
    let body = attachment ? "" : "Meet at four."
    let file = attachment ? "Agenda.pdf" : ""
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{app},
        targetAt:{ _ in ClickTarget(app:app,window:"Compose",role:route == "custom" ? "AXGroup" : "AXButton",
                                   label:sink.label,windowID:1) },
        messageField:{ _ in !assistant },
        focus:{ ("AXTextArea",chat ? "Message Robin" : route == "lateLabel" && !sink.late ? "" : "Message Body","Compose") },
        draft:{assistant || (route == "lateValue" && !sink.late) ? nil : sink.body})
    let mapping = Mapping(shotW:100,shotH:100,display:screen)
    t.decide = { [unowned t] call in
        await t.loop.review(call,bridge:bridge,denyRisky:false) { _ in
            panels.append(t.loop.timedReview ? t.loop.reviewSeconds : 0)
            #expect(sink.receipts.isEmpty)
            guard t.loop.timedReview else { return false }
            if cancel { t.loop.reviewSource = "escape"; return false }
            sink.late = true
            if route == "changed" { sink.label = "Delete" }
            t.clock.advance(.seconds(5))
            #expect(sink.receipts.isEmpty)
            t.loop.reviewSource = "countdown"
            return true
        }
    }
    t.dispatch = { act,approved in
        if approved { dispatches += 1 }
        return await bridge.run(act,confirmed:approved)
    }
    try await t.start()
    defer { t.loop.stop() }
    if !chat {
        try await t.say("Draft for \(sink.to): \(body)\(file). Wait for me before sending.")
        t.delegate("compose")
        try await t.look("compose")
        sink.file = file
        if !body.isEmpty {
            let id = "f_\(t.line.frames)"
            bridge.record(id:id,mapping:mapping)
            let result = await bridge.run(Act(frameID:id,commands:[.type(body)]))
            try #require(result.results == [.ok] && sink.body == body)
        }
        try await t.answer("Ready for review.")
    }
    try await t.say(chat ? "Send Robin: Meet at four." : "Looks good. Send it")
    t.delegate("submit")
    try await t.look("submit")
    let id = "f_\(t.line.frames)"
    bridge.record(id:id,mapping:mapping)
    if chat { sink.body = body }
    let command = route == "shortcutKey" ? #"{"do":"key","chord":"cmd+return"}"# : keyboard ? #"{"do":"key","chord":"return"}"# : #"{"do":"click","x":80,"y":80}"#
    let kind = assistant ? "assistant" : attachment ? "attachment" : "message"
    let base = #"{"frame_id":"\#(id)","commands":[\#(command)]"#
    let call: String
    switch route {
    case "partialTag": call = base + #","review":"routine_send","send":{"kind":"message"}}"#
    case "tagOnly": call = base + #","review":"routine_send"}"#
    case "payment": call = base + #","review":"explicit"}"#
    case "localButton","delete": call = base + "}"
    case "conflict","unclear","consequential","withoutReview":
        let authority = route == "withoutReview" ? "ordinary" : route
        call = base + #","send":{"kind":"message","authority":"\#(authority)"}}"#
    default: call = base + #","review":"routine_send","review_seconds":5,"send":{"kind":"\#(kind)","recipient":"\#(sink.to)","authority":"ordinary","window_only":false,"action":"Send","body":"\#(body)"}}"#
    }
    let start = t.clock.now
    // Nothing declared: the button is itself called Send, so the click has the same card (SPEC 1.12).
    try await t.review("deliver",arguments:call)
    try await t.until("delivery result") { t.line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == "deliver" } }
    // Only the model's declaration asks for a card or a Yes. A label with "money" or "delete" in it, a doubt
    // about authority and a button that changes under the card all keep the ordinary five seconds.
    let manual = route == "payment", held = cancel || manual
    #expect(panels == (manual ? [0] : [5]))
    #expect(t.clock.now - start == .seconds(held ? 0 : 5))
    #expect(dispatches == (held ? 0 : 1))
    #expect(sink.receipts == (held ? [] : [[sink.to,body,file]]))
    print("SURFACE \(route) panels=\(panels) dispatches=\(dispatches) receipts=\(sink.receipts.count)")
    await t.finish()
}

@MainActor @Test(arguments:[true,false],["late","fresh","lateOpaque","noise","spokenReissue","levelFirst"])
func voiceCancellationAndFreshRequest(readable:Bool,route:String) async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    try await t.loop.submit("Send Robin: See you at lunch")
    try await t.drop()
    try await t.look("inspect")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:t.log),layout:{[screen]},front:{1},appName:{"Chat"},
        messageField:{_ in readable},focus:{("AXTextField","Message Robin","Robin")},draft:{"See you at lunch"})
    var submit = #"{"send":{"authority":"ordinary","action":"send","kind":"message","recipient":"Robin","window_only":false,"body":"See you at lunch"},"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send"}"#
    let again = submit.replacingOccurrences(of:#""kind":"message""#,with:#""kind":"repeat""#)
    var cards = [Bool]()
    let spoken = route == "noise" || route == "levelFirst"
    t.decide = { [unowned t] _ in
        bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
        return await t.loop.review(submit,bridge:bridge,denyRisky:false) { _ in
            cards.append(t.loop.timedReview)
            do {
                if cards.count == 1 {
                    if spoken { try await t.sound() }
                    if route == "levelFirst" { try await t.say("Cancel", " that") }
                    if !spoken { try await t.modelStops("Cancel"," that") }
                }
            } catch { Issue.record(error) }
            // Sound and words leave the card open. It runs out.
            #expect(Task.isCancelled == (cards.count == 1 && !spoken))
            let escape = cards.count == 2 && route.hasPrefix("late")
            t.loop.reviewSource = escape ? "escape" : "countdown"
            return !escape
        }
    }
    func ran() -> Int { t.lines.reduce(0) { $0 + $1.executed.count } }
    try await t.review("lunch")
    #expect(cards == [true] && ran() == (spoken ? 1 : 0))
    #expect(!t.loop.denialStanding)
    if !spoken {
        // The stop says what it ended, and the turn goes on.
        try await t.until("reply to stop") { t.line.sent.contains { (($0["item"] as? Object)?["call_id"] as? String)?.hasPrefix("halt") == true } }
        let reply = t.line.sent.last { (($0["item"] as? Object)?["call_id"] as? String)?.hasPrefix("halt") == true }
        #expect(String(describing:reply).contains("lunch"))
    }
    // The model has the words that were said under the card.
    if route != "noise" {
        #expect(t.line.sent.contains { String(describing:$0).contains("Cancel that") })
    }
    try await t.answer(spoken ? "Sent." : "Cancelled.")
    if spoken || route == "spokenReissue" {
        t.clock.advance(.seconds(3))
        try await t.say("Send it.")
        t.delegate("retry")
        try await t.look("retry")
        submit = again
        try await t.review("newSubmission")
        #expect(cards == [true,true] && ran() == (spoken ? 2 : 1))
        await t.finish()
        return
    }
    if route.hasPrefix("late") {
        // The model proposes the message again. It gets a card of its own, and Escape ends that one.
        try await t.say("Is it still there?")
        t.delegate("cancel")
        try await t.look("cancel")
        if route == "lateOpaque" {
            submit = #"{"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send"}"#
        }
        try await t.review("retry")
        #expect(cards == [true,true] && ran() == 0 && t.loop.denialStanding)
        try await t.answer("Cancelled.")
    }
    let before = cards.count
    try await t.drop()
    try await t.say("I changed my mind. Send Robin the lunch message now.")
    t.delegate("newSend")
    try await t.look("newSend")
    submit = again
    try await t.review("newRelease")
    #expect(cards == Array(repeating:true,count:before + 1) && ran() == 1)
    await t.finish()
}


@MainActor @Test(arguments:[true,false],["create","revise","status","different","cancel","observe","opaque","unreadableMismatch","unreadableMatch"])
func requestedSendAfterWait(renew:Bool, path:String) async throws {
    let t=Talk()
    t.loop.describeConfirmation=true
    try await t.start()
    let whereTo="alex@example.invalid"
    let request="As soon as the flight PDF is ready, send it as an attachment to Alex at alex@example.invalid."
    let wait="The flight PDF is ready."
    if path=="revise" || path=="observe" {
        try await t.loop.submit("Watch the PDF and tell me when it is ready.")
        try await t.tasks(["op":"create","send_to":"alex@example.invalid","goal":"Watch the flight PDF"])
        try await t.tasks(["op":"wait","id":"t1","condition":wait])
        try await t.answer("Checking.")
    }
    if path != "observe" {
        try await t.loop.submit(request)
        let op=path=="revise" ? "revise" : "create"
        var obj:Object=["op":op,"goal":"Email the completed PDF to Alex at alex@example.invalid.","send_to":whereTo]
        if op=="revise" { obj["id"]="t1" }
        try await t.tasks(obj)
        try await t.tasks(["op":"wait","id":"t1","condition":wait])
        try await t.answer("Waiting for the PDF.")
    }
    if path=="status" {
        try await t.loop.submit("Did you send it yet?")
        try await t.tasks(["op":"list","keep_updates":["t1"],"follow_up":"Did you send it yet?"])
        try await t.answer("The PDF is still in progress.")
    }
    if path=="cancel" {
        try await t.loop.submit("Cancel the email.")
        try await t.tasks(["op":"cancel","id":"t1"])
        try await t.answer("Cancelled.")
    }
    if renew { try await t.drop() }
    t.clock.advance(.seconds(30))
    await t.loop.pump(changed:true,now:t.clock.now)
    if path=="cancel" {
        #expect(!t.brain.hostTurn)
    } else {
        try #require(t.brain.hostTurn)
        let screen=DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
        let address = path=="unreadableMatch" ? whereTo : "other@example.invalid"
        let b=ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Paper Plane"},
            messageField:{_ in path.hasPrefix("unreadable")},
            focus:{path.hasPrefix("unreadable") ? ("AXTextArea","Message to " + address,"Inbox") : ("","","")},
            draft:{nil})
        b.record(id:"frame",mapping:Mapping(shotW:100,shotH:100,display:screen))
        var timers=[Bool](), card=""
        var a = #"{"frame_id":"frame","commands":[{"do":"click","x":60,"y":47}],"review":"routine_send","send":{"kind":"attachment","recipient":"\#(whereTo)","authority":"ordinary","window_only":false}}"#
        if path=="different" {a=a.replacingOccurrences(of:whereTo,with:"wrong@example.invalid")}
        if path=="opaque" || path.hasPrefix("unreadable") {a = #"{"frame_id":"frame","commands":[{"do":"click","x":60,"y":47}],"review":"routine_send"}"#}
        let result=await t.loop.review(a,bridge:b,denyRisky:false) { text in
            card = text
            timers.append(t.loop.timedReview && t.loop.reviewSeconds==5)
            return false
        }
        // The model decides. An address that differs from the task is shown on the card.
        #expect(timers == [true])
        #expect(result == .declined)
        if path=="different" { #expect(card.contains("wrong@example.invalid")) }
        if path.hasPrefix("unreadable") { #expect(card.contains(address)) }
    }
    await t.finish()
}

@MainActor @Test(arguments:["ordinary","wrongRecipient","missingAnswer","unclear","consequential","conflict","attachment"])
func sendAuthorityAgainstObservedTarget(route:String) async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    try await t.loop.submit("Send the final schedule to Robin.")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Courier"})
    let name = route == "wrongRecipient" ? "Lee" : "Robin"
    bridge.assistantComposer = { _ in
        route == "missingAnswer" || route == "attachment" ? nil : .init(destination:name,text:"Schedule",assistant:false)
    }
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let authority = ["unclear","conflict","consequential"].contains(route) ? route : "ordinary"
    let kind = route == "missingAnswer" ? "answer" : route == "attachment" ? "attachment" : "message"
    let raw = #"{"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send","send":{"authority":"\#(authority)","kind":"\#(kind)","recipient":"Robin"}}"#
    var prompts = [Bool]()
    let result = await t.loop.review(raw,bridge:bridge,denyRisky:false) { _ in
        prompts.append(t.loop.timedReview)
        return false
    }
    #expect(prompts == [true])
    #expect(result != .approved)
    await t.finish()
}

@MainActor @Test func completeRecipientCanFollowAnEmbeddedMatch() async throws {
    let w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    w.beforePress = {}
    w.box.to = "Jo"
    try await w.start(source:"escape",request:"Tell Jordan first, then send to Jo.")
    try await w.propose()
    #expect(w.cards.first?.contains("Send to Jo\n") == true && w.box.posts == [["Jo","Hello"]])
}

@MainActor @Test(arguments:["opaque","readable","noActivation","nextUpdate","explicitRepeat","changedRecipient"])
func standingUpdateAfterDispatch(route:String) async throws {
    final class Inbox: EventPoster {
        var keys = 0
        func post(_ event: OSEvent) { if event.kind == .keyDown { keys += 1 } }
    }
    let inbox = Inbox(), t = Talk(poster:inbox)
    t.loop.describeConfirmation = true
    try await t.start()
    try await t.loop.submit("Send Robin the timetable and keep sending updates.")
    try await t.tasks(["op":"create","goal":"Timetable","send_to":"Robin"])
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let map = Mapping(shotW:100,shotH:100,display:screen)
    let b = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Courier"})
    var text = "Platform 5", name = "Robin"
    b.assistantComposer = { _ in route == "opaque" ? nil : .init(destination:name,text:text) }
    var timers = [Bool](), card = ""
    func attempt(repeatRequest:Bool = false) async -> ToolBridge.Review {
        b.record(id:"f",mapping:map)
        let kind = repeatRequest ? "repeat" : "message"
        let call = #"{"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send","send":{"authority":"ordinary","kind":"\#(kind)","recipient":"Robin","body":"\#(text)"}}"#
        return await t.loop.review(call,bridge:b,denyRisky:false) { shown in
            card = shown
            timers.append(t.loop.timedReview)
            t.loop.reviewSource = t.brain.hostTurn ? "tab" : "countdown"
            return true
        }
    }
    try #require(await attempt() == .approved)
    if route != "noActivation" {
        try await t.reviewExecutor.execute(.key(["return"]),mapping:map,ticket:t.reviewExecutor.generation)
    }
    t.brain.onApprovedBatchEnd?()
    try await t.tasks(["op":"wait","id":"t1","condition":"Timetable changed"])
    try await t.answer("Watching.")
    try await t.drop()
    if route == "explicitRepeat" {
        try await t.loop.submit("Please send that one again.")
        #expect(await attempt(repeatRequest:true) == .approved)
        #expect(timers == [true,true])
    } else {
        try await t.loop.submit("Any changes?")
        try await t.tasks(["op":"list","keep_updates":["t1"],"follow_up":"Any changes?"])
        try await t.answer("Checking.")
        t.clock.advance(.seconds(30))
        await t.loop.pump(changed:true,now:t.clock.now)
        try #require(t.brain.hostTurn)
        if route == "nextUpdate" { text = "Platform 7" }
        if route == "changedRecipient" { name = "Lee" }
        let verdict = await attempt()
        // A second message in the same standing request gets its own card, the same one included.
        #expect(verdict == .approved && timers == [true,true])
        #expect(card.contains(name) && card.contains(text))
    }
    #expect(inbox.keys == (route == "noActivation" ? 0 : 1))
    await t.finish()
}

@MainActor @Test(arguments:["recipient","body","layout","matching","secret","ordinary","post","comment","amount"])
func observedSendEvidence(route:String) async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    let post = route == "post" || route == "comment"
    try await t.loop.submit(post ? "Publish my update as a public " + route : "Send Robin the update")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let name = route == "recipient" ? "Lee" : "Robin"
    let label = route == "layout" ? "Message Body" : "Message " + name
    let body = route == "secret" ? "My password is example" : route == "ordinary" ? "risk-assessment" : "Total 3.15"
    let draft = route == "body" ? "Other message" : route == "amount" ? "Total 315" : body
    let b = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Bulletin"},
        targetAt:{_ in ClickTarget(app:"Bulletin",window:"Board",role:"AXButton",label:route.capitalized,windowID:3)},
        messageField:{_ in !post},focus:{("AXTextField",label,route == "layout" ? "New mail" : name)},draft:{draft})
    b.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let command = post ? #"{"do":"click","x":30,"y":65}"# : #"{"do":"key","chord":"return"}"#
    let raw = #"{"frame_id":"f","commands":[\#(command)],"review":"routine_send","send":{"authority":"ordinary","kind":"message","recipient":"\#(post ? "Board" : "Robin")","body":"\#(body)"}}"#
    var prompts = [Bool](), card = ""
    let verdict = await t.loop.review(raw,bridge:b,denyRisky:false) { shown in
        card = shown
        prompts.append(t.loop.timedReview)
        return false
    }
    // The card shows what the screen shows, whatever the model expected there.
    #expect(prompts == [true] && verdict == .declined)
    #expect(card.contains(draft))
    if !post, route != "layout" { #expect(card.contains(name)) }
    await t.finish()
}

@MainActor @Test(arguments:[false,true],["named","other","unnamed","repeatedName","possessive","wrong"])
func sendWithTwoWaitingTasks(renew:Bool,route:String) async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    let query = route == "repeatedName" ? "When the Samsung quote is ready, send it to Sam." :
        route == "possessive" ? "Send the quote to Sam’s chat when ready." : "When ready, send the quote to Sam."
    try await t.loop.submit(query + " Also monitor the map.")
    try await t.tasks(["op":"create","goal":"Watch the map"])
    try await t.tasks(["op":"wait","id":"t1","condition":"Map is ready"])
    try await t.tasks(["op":"create","goal":"Send quote","send_to":"Sam"])
    try await t.tasks(["op":"wait","id":"t2","condition":"Quote ready"])
    try await t.answer("Waiting.")
    if renew { try await t.drop() }
    t.clock.advance(.seconds(30))
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.loop.board.checked.count == 2)
    if route != "unnamed" {
        try await t.tasks(["op":"progress","id":route == "other" ? "t1" : "t2","note":"File is ready"])
    }
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let b = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Courier"})
    b.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let who = route == "wrong" ? "Lee" : "Sam"
    let raw = #"{"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send","send":{"authority":"ordinary","kind":"attachment","recipient":"\#(who)"}}"#
    var timers = [Bool]()
    _ = await t.loop.review(raw,bridge:b,denyRisky:false) { _ in
        timers.append(t.loop.timedReview)
        return false
    }
    #expect(timers == [true])
    await t.finish()
}

@MainActor @Test(arguments:["focus","payment","delete","distinct","same"])
func activationIsSeparateFromPreparation(route:String) async throws {
    final class Receiver: EventPoster {
        var sends = 0, presses = 0
        func post(_ event: OSEvent) {
            if event.kind == .mouseDown || event.kind == .keyDown && event.key == "delete" { presses += 1 }
            if event.kind == .mouseUp, event.x == 70 { sends += 1 }
        }
    }
    let sink = Receiver(), t = Talk(poster:sink)
    t.loop.describeConfirmation = true
    try await t.start()
    try await t.loop.submit("Send Robin the update.")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let first = route == "payment" ? "Send money" : route == "focus" ? "Message Robin" : "Send"
    let b = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Courier"},
        targetAt:{ point in
            ClickTarget(app:"Courier",window:point.x == 70 ? "Review" : "Draft",
                        role:point.x == 20 && route == "focus" ? "AXTextField" : "AXButton",
                        label:point.x == 70 ? "Send" : first,windowID:point.x == 70 ? 42 : 41)
        })
    var reviews = [Bool]()
    func press(_ x:Int) async throws -> ToolBridge.Review {
        b.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
        let command = route == "delete" ? #"{"do":"key","chord":"cmd+delete"}"# : #"{"do":"click","x":\#(x),"y":40}"#
        let details = ["same","distinct"].contains(route) ? "" : #","send":{"kind":"message","authority":"ordinary","recipient":"Robin","body":"Update"}"#
        let call = #"{"frame_id":"f","commands":[\#(command)],"review":"\#(route == "payment" ? "explicit" : "routine_send")"\#(details)}"#
        let decision = await t.loop.review(call,bridge:b,denyRisky:false) { label in
            reviews.append(t.loop.timedReview)
            if ["payment","delete"].contains(route) { #expect(label.lowercased().contains(route == "payment" ? "send money" : "delete")) }
            return route != "payment"
        }
        if decision == .approved {
            let act = try JSONDecoder().decode(Act.self,from:Data(call.utf8))
            let result = await b.run(act,confirmed:true)
            #expect(result.results == [.ok])
            t.brain.onApprovedBatchEnd?()
        }
        return decision
    }
    let initial = try await press(20)
    // The declared payment waits for a Yes. The same kind of key without a declaration counts down.
    if route == "payment" { #expect(initial == .declined && reviews == [false] && sink.presses == 0) }
    else if route == "delete" { #expect(initial == .approved && reviews == [true] && sink.presses == 1) }
    else {
        try #require(initial == .approved)
        let next = try await press(route == "same" ? 20 : 70)
        // Every press has its own card. An earlier one blocks nothing.
        #expect(next == .approved && reviews == [true,true])
        #expect(sink.presses == 2 && sink.sends == (route == "same" ? 0 : 1))
    }
    await t.finish()
}

@MainActor @Test(arguments:["differentApp","uncertain"])
func renewedMessageOutsideOriginalEditor(route:String) async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    try await t.start()
    try await t.loop.submit("Open the timetable.")
    let prior = route == "uncertain" ? Command.key(["return"]) : .openApp("Browser")
    try #require(t.loop.guardEffect(Act(frameID:"old",commands:[prior]),approved:route == "uncertain") == nil)
    t.loop.effectFinished(BatchResult([.ok]))
    try await t.drop()
    try await t.look("now")
    try await t.answer("Checked.")
    try await t.loop.submit("Send Robin the timetable.")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let b = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{222},appName:{"Courier"})
    let editor = DesktopSafety.EditorIdentity(field:AXUIElementCreateApplication(222),window:AXUIElementCreateApplication(223),title:"Robin",document:"a")
    b.assistantComposer = { _ in .init(destination:"Robin",text:"Timetable",editor:editor) }
    b.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    var timers = [Bool]()
    let raw = #"{"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send","send":{"authority":"ordinary","kind":"message","recipient":"Robin"}}"#
    _ = await t.loop.review(raw,bridge:b,denyRisky:false) { _ in timers.append(t.loop.timedReview); return false }
    #expect(timers == [true])
    await t.finish()
}

@MainActor @Test(arguments:[true,false])
func unnamedDenialCannotCompleteARelatedTask(named:Bool) async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Track the map and send the timetable.")
    try await t.create("Map")
    try await t.create("Send timetable")
    try await t.answer("Both tasks are open.")
    try await t.loop.submit("Send the update.")
    if named { try await t.tasks(["op":"progress","id":"t2","note":"Draft ready"]) }
    t.brain.onRefused?()
    if named {
        #expect(t.loop.board.isDeclined("t2"))
        #expect(!t.loop.board.isDeclined("t1"))
    } else {
        #expect(!t.loop.board.isDeclined("t1") && !t.loop.board.isDeclined("t2"))
    }
    await t.finish()
}

@MainActor @Test func watchReportsWhetherScopeSurvived() {
    let board = TaskBoard(clock:ManualClock())
    let accepted = board.handle(["op":"create","goal":"Report updates","send_to":"Sam"],turn:.user,request:1)
    #expect((accepted["task"] as? Object)?["send_to"] as? String == "Sam")
    let revised = board.handle(["op":"revise","id":"t1","goal":"Watch"],turn:.user,request:3)
    #expect((revised["task"] as? Object)?["send_to"] == nil)
}

// Feed model packets through the live session review binding. The declaration picks the card and
// macOS's own approval stays with the user. No label, recipient or wording refuses a press.
@MainActor @Test(arguments:["payment","grant","remove","close","wrongChat","changedText","opaque","file","post","reply","otherShortcut","deny","permitted","permission","timedPay","timedDelete","invalid","unclear","explicit","sensitive","systemDialog"])
func reviewBindingChecksObservedEffect(_ route:String) async throws {
    final class Sink: EventPoster {
        var posts = 0
        func post(_ e:OSEvent) {
            if e.kind == .mouseDown || (e.kind == .keyDown && ["d","w","delete","return"].contains(e.key ?? "")) { posts += 1 }
        }
    }
    let sink = Sink()
    let t = Talk(poster:sink)
    defer { t.loop.stop() }
    let window = AXUIElementCreateApplication(1111)
    t.loop.activeWindow = { window }
    t.loop.describeConfirmation = true
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let label = ["payment":"Send money","grant":"Allow","opaque":"","file":"Send (⌘Enter)",
                 "permitted":"Confirm booking","permission":"Share project","timedPay":"Pay","timedDelete":"Delete",
                 "explicit":"Confirm","sensitive":"Send","systemDialog":"Allow","post":"Post","reply":"Comment"][route] ?? "Send"
    let chord = ["remove":"cmd+delete","close":"cmd+w","otherShortcut":"cmd+shift+d","wrongChat":"return"][route]
    let current = route == "wrongChat" ? "Lee" : "Board"
    let field = route == "wrongChat" ? "Message Lee" : "Message Body"
    let observed = route == "sensitive" ? "password reference" : route == "changedText" ? "Total 35" : route == "file" ? "" : "Total 3.50"
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Work area"},
        targetAt:{ _ in ClickTarget(app:"Work area",window:current,role:"AXButton",label:label,windowID:1) },
        messageField:{_ in true},focus:{("AXTextArea",field,current)},draft:{observed},sendLike:{_ in false})
    if route == "systemDialog" { bridge.readActivation = { _,_ in .init(protected:true) } }
    var cards = [String](), timed = [Bool]()
    t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:route == "deny") { [unowned t] description in
        cards.append(description)
        timed.append(t.loop.timedReview)
        guard t.loop.timedReview else { return false }
        t.clock.advance(.seconds(5))
        t.loop.reviewSource = "countdown"
        return true
    }
    t.dispatch = { act,approved in await bridge.run(act,confirmed:approved) }
    try await t.start()
    let request = ["post","reply"].contains(route) ? "Publish the update" : "Send the current draft to Robin."
    let instructions = ["permitted":"Confirm the displayed booking now.", "permission":"Share this project with my teammate.",
                        "explicit":"Delete the selected record."]
    try await t.say(instructions[route] ?? request)
    t.delegate("send")
    try await t.look("inspect")
    let id = "f_\(t.line.frames)"
    bridge.record(id:id,mapping:Mapping(shotW:100,shotH:100,display:screen))
    let command:Object = chord.map { ["do":"key","chord":$0] } ?? ["do":"click","x":20,"y":40]
    let intent:Object = ["kind":route == "file" ? "attachment" : "message", "authority":"ordinary",
                         "recipient":"Robin", "body":route == "file" ? "" : "Total 3.50"]
    var call:Object = ["frame_id":id,"commands":[command],"review":"routine_send","send":intent]
    if ["permitted","permission","timedPay","timedDelete","invalid","explicit"].contains(route) {
        call["send"] = nil
        call["review"] = route == "invalid" ? "other" : route == "explicit" ? "explicit" : "countdown"
    }
    if route == "unclear" { call["send"] = ["kind":"message","authority":"unclear"] }
    if route == "sensitive" { call["send"] = ["kind":"message","authority":"ordinary","body":observed] }
    let raw = String(decoding:try JSONSerialization.data(withJSONObject:call),as:UTF8.self)
    try await t.review("commit",arguments:raw)
    if route == "explicit" {
        #expect(timed == [false])
        #expect(cards.first?.contains(chord ?? label) == true)
        #expect(sink.posts == 0)
    } else if ["deny","invalid","systemDialog"].contains(route) {
        #expect(cards.isEmpty && sink.posts == 0)
    } else {
        #expect(timed == [true])
        if ["permitted","permission","timedPay","timedDelete"].contains(route) { #expect(cards.first?.contains(label) == true) }
        if route == "wrongChat" { #expect(cards.first?.contains("Lee") == true) }
        if route == "changedText" || route == "sensitive" { #expect(cards.first?.contains(observed) == true) }
        #expect(sink.posts == 1)
    }
    await t.finish()
}

// A second press of the same button is the model's decision. It gets its own card, which the user
// can stop, however either press was classified and whether or not the button has a label.
@MainActor @Test(arguments:["Send","Send (⌘Enter)","","Post"], [false,true])
func reclassifiedActivationUsesPriorEvidence(_ label:String,_ otherFirst:Bool) async throws {
    final class Sink: EventPoster {
        var posts = 0
        func post(_ e:OSEvent) { if e.kind == .mouseDown { posts += 1 } }
    }
    let sink = Sink()
    let t = Talk(poster:sink)
    defer { t.loop.stop() }
    t.loop.describeConfirmation = true
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Work area"},
        targetAt:{ _ in ClickTarget(app:"Work area",window:"Board",role:"AXButton",label:label,windowID:1) },
        messageField:{_ in true},focus:{("AXTextArea","Message Body","Board")},draft:{"Summary"},sendLike:{_ in false})
    try await t.start()
    try await t.loop.submit("Send the summary once.")
    var cards = 0
    func attempt(_ first:Bool,stop:Bool = false) async throws -> ToolBridge.Review {
        let mode = first == otherFirst ? "countdown" : "routine_send"
        let info = mode == "countdown" ? "" : #","send":{"authority":"ordinary","kind":"message","recipient":"Robin","body":"Summary"}"#
        let raw = #"{"frame_id":"f","commands":[{"do":"click","x":30,"y":40}],"review":"\#(mode)"\#(info)}"#
        bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
        let answer = await t.loop.review(raw,bridge:bridge,denyRisky:false) { _ in
            #expect(t.loop.timedReview)
            cards += 1
            if stop { t.clock.advance(.seconds(1)); t.loop.reviewSource = "button"; return false }
            t.clock.advance(.seconds(5))
            t.loop.reviewSource = "countdown"
            return true
        }
        if answer == .approved {
            let act = try JSONDecoder().decode(Act.self,from:Data(raw.utf8))
            _ = await bridge.run(act,confirmed:true)
            t.brain.onApprovedBatchEnd?()
        }
        return answer
    }
    #expect(try await attempt(true) == .approved)
    let start = t.clock.now
    #expect(try await attempt(false) == .approved)
    #expect(cards == 2 && sink.posts == 2 && t.clock.now - start == .seconds(5))
    #expect(try await attempt(true,stop:true) == .declined)
    #expect(cards == 3 && sink.posts == 2)
    await t.finish()
}

// Exercise tool decoding, unclassified preflight, review and the event boundary.
// Only the model's declaration asks for a Yes. A clicked button with one of the listed words has the five-second
// card without one (SPEC 1.12).
private let irreversibleControls = [
    "Buy now","Place order","Confirm payment","Transfer money","Donate","Subscribe",
    "Remove","Erase","Move to Trash","Empty Trash","Discard","Submit payment",
    "Send payment","Pagar","Eliminar","Pay","Send money","Delete","Purchase","删除","支付"
]
private let manualControls = ["Allow","Authorize","Approve","Grant access","Sign in"]
private let ordinaryControls = ["Send email","Send now","Send anyway","Reply all","Submit","Publish","Post comment","Send (⌘Enter)"]

@MainActor private func controlPacket(_ label:String,_ tag:String,yes:Bool, payment:Bool = false, effect:String? = nil, system:Bool = false) async throws {
    final class Sink: EventPoster {
        var clicks = 0
        func post(_ e:OSEvent) { if e.kind == .mouseDown { clicks += 1 } }
    }
    let sink = Sink(), screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let t = Talk(poster:sink)
    defer { t.loop.stop() }
    t.loop.describeConfirmation = true
    let window = AXUIElementCreateApplication(1111)
    t.loop.activeWindow = { window }
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Workspace"},
        targetAt:{_ in ClickTarget(app:"Workspace",window:"Workspace",role:"AXButton",label:label,windowID:5)},
        messageField:{_ in false},focus:{("AXGroup","","Workspace")},draft:{nil})
    if system { bridge.readActivation = { _,_ in .init(protected:true) } }
    var timers = [Bool](), cards = [String]()
    t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned t] description in
        timers.append(t.loop.timedReview)
        cards.append(description)
        if t.loop.timedReview {
            t.clock.advance(.seconds(5))
            t.loop.reviewSource = "countdown"
            return true
        }
        t.loop.reviewSource = "button"
        return yes
    }
    t.dispatch = { act,approved in await bridge.run(act,confirmed:approved) }
    try await t.start()
    try await t.say(payment ? "Pay the displayed invoice." : "Use the selected control", label)
    t.delegate("task")
    try await t.look("inspect")
    let id = "f_\(t.line.frames)"
    bridge.record(id:id,mapping:Mapping(shotW:100,shotH:100,display:screen))
    var call:Object = ["frame_id":id,"commands":[["do":"click","x":20,"y":40]]]
    if !tag.isEmpty { call["review"] = tag }
    if effect != nil { t.line.legacyActions = false }
    if let effect, effect != "missing" { call["effect"] = effect }
    let raw = String(decoding:try JSONSerialization.data(withJSONObject:call),as:UTF8.self)
    try await t.plain("activate",arguments:raw)
    // Only the model's own declaration asks for a Yes.
    let explicit = effect == "payment" || effect == "deletion" || effect == nil && tag == "explicit"
    let named = ["Send","Submit","Publish","Reply","Post","Pay","Delete","Purchase","删除","支付"].contains { label.split(separator:" ").first.map(String.init) == $0 }
    let direct = !named && (effect == "none" || effect == nil && tag.isEmpty)
    // macOS's own approval, and a packet without a known effect, press nothing.
    if system || ["security","missing","unexpected"].contains(effect ?? "") { #expect(timers.isEmpty && sink.clicks == 0) }
    else {
        #expect(timers == (direct ? [] : [!explicit]))
        if !direct { #expect(cards.first?.contains(label) == true) }
        #expect(sink.clicks == (explicit && !yes ? 0 : 1))
    }
    await t.finish()
}

// Declared none, a click on a button that reads like a send still has its one card and runs once (SPEC 1.12). Any
// other name runs at once.
@MainActor @Test(arguments:["Send","Publish","Reply all"],[false,true])
func conflictingLocalEffectRequiresCorrection(label:String,corrected:Bool) async throws {
    try await controlPacket(label,"",yes:corrected,effect:"none")
    try await controlPacket("Archive","",yes:corrected,effect:"none")
}

@MainActor @Test(arguments:["Send","Confirm and send","Submit","Post","Continue","转出","Überweisen"])
func contextualPaymentKeepsDecision(_ label:String) async throws {
    for yes in [false,true] {
        try await controlPacket(label,"explicit",yes:yes,payment:true)
    }
}

@MainActor @Test(arguments:irreversibleControls,["","routine_send","countdown","explicit"])
func irreversibleControlNeedsDecision(_ label:String,_ tag:String) async throws {
    try await controlPacket(label,tag,yes:false)
    try await controlPacket(label,tag,yes:true)
}

@MainActor @Test(arguments:manualControls,["","routine_send","countdown","explicit"])
func approvalStaysManual(_ label:String,_ tag:String) async throws {
    // In an ordinary app these are ordinary buttons. In a real macOS dialog the hand is the user's.
    try await controlPacket(label,tag,yes:true)
    try await controlPacket(label,tag,yes:false)
    try await controlPacket(label,tag,yes:true,system:true)
}

@MainActor @Test(arguments:ordinaryControls)
func ordinaryControlCountsDown(_ label:String) async throws {
    try await controlPacket(label,"routine_send",yes:false)
}
// What decides the path is the model's declaration. The first table is the decoder. The second opens the
// product's own card for every combination of what a model can say about a message, what this Mac can read
// of it, and what happened before: 4 authorities, 7 kinds, 3 destinations, 6 facts, a real reconnect after
// an unproved send, and a goal of another request. Each one gets its own five seconds.
@MainActor @Test func timerEvidenceAcrossRequests() async throws {
    let authorities = ["ordinary","conflict","consequential","unclear"]
    let kinds = ["message","assistant","answer","repeat","attachment","edit","clarify"]
    var checked = 0, timed = 0
    for authority in authorities {
        for kind in kinds {
            for effect in ["external","payment","deletion","unknown","none","security"] {
                for only in [false,true] {
                    let raw = #"{"frame_id":"f","effect":"\#(effect)","commands":[{"do":"key","chord":"return"}],"send":{"kind":"\#(kind)","authority":"\#(authority)","recipient":"Robin","window_only":\#(only)}}"#
                    let act = try JSONDecoder().decode(Act.self,from:Data(raw.utf8))
                    let mode:Act.ReviewMode? = switch effect {
                    case "payment","deletion": .explicit
                    case "security": .invalid
                    case "none" where kind == "edit": nil
                    default: .routine_send
                    }
                    #expect(act.review == mode)
                    checked += 1
                    if act.review == .routine_send { timed += 1 }
                }
            }
        }
    }
    #expect(checked == 336 && timed == 160)

    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1), map = Mapping(shotW:100,shotH:100,display:screen)
    let editor = DesktopSafety.EditorIdentity(field:AXUIElementCreateApplication(6666),
        window:AXUIElementCreateApplication(5555),title:"Study notes",document:"topic")
    var cards = 0, sent = 0, choices = 0
    for renewed in [false,true] {
        for otherGoal in [false,true] {
            let t = Talk()
            defer { t.loop.stop() }
            t.loop.describeConfirmation = true
            try await t.start()
            try await t.loop.submit(otherGoal ? "Tidy the notes" : "Send Robin the update")
            try await t.create(otherGoal ? "Tidy the notes" : "Send Robin the update")
            if renewed {
                let press = Act(frameID:"old",commands:[.key(["return"])])
                try #require(t.loop.guardEffect(press,approved:true) == nil)
                t.loop.effectFinished(BatchResult([.ok]))
            }
            try await t.answer()
            if renewed {
                try await t.drop()
                try #require(t.loop.ledger.uncertainNote() != nil)
            }
            try await t.loop.submit("Send Robin the update now")
            var front: pid_t = 1, bits = 0
            func flag(_ n:Int) -> Bool { bits & (1 << n) != 0 }
            // window_only, private text, a known editor, an attachment, a field this Mac can read,
            // another app that comes to the front while the card is open.
            let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{front},appName:{ front == 1 ? "Workspace" : "Music" },
                messageField:{ _ in flag(4) },focus:{ flag(4) ? ("AXTextArea","Message Robin","Workspace") : ("AXGroup","","Workspace") },
                draft:{ flag(4) ? (flag(1) ? "My password is sensitive" : "Update") : nil })
            bridge.readEditor = { flag(2) ? editor : nil }
            bridge.readAttachments = { flag(3) ? [.init(label:"notes.pdf",fileName:"notes.pdf")] : [] }
            bridge.record(id:"f",mapping:map)
            for authority in authorities { for kind in kinds { for destination in ["Workspace","Study notes","Other"] { for value in 0..<64 {
                bits = value
                // A declared payment or deletion waits for a Yes, here with each of the six facts alone and with all of them.
                let alone = [0,1,2,4,8,16,32,63].contains(value) && renewed && otherGoal
                for effect in alone ? ["external","payment","deletion"] : ["external"] {
                    front = 1
                    let raw = #"{"frame_id":"f","effect":"\#(effect)","commands":[{"do":"key","chord":"return"}],"send":{"kind":"\#(kind)","authority":"\#(authority)","recipient":"\#(destination)","window_only":\#(flag(0))}}"#
                    let ending = ["countdown","button","escape","typed"][(value + (value >> 2) + destination.count) % 4]
                    var shown = [Bool](), seconds = 0
                    let result = await t.loop.review(raw,bridge:bridge,denyRisky:false) { _ in
                        shown.append(t.loop.timedReview)
                        seconds = t.loop.reviewSeconds
                        if flag(5) { front = 2 }
                        t.loop.reviewSource = ending
                        return ending == "countdown"
                    }
                    let ordinary = effect == "external"
                    guard shown == [ordinary], !ordinary || seconds == 5, result == (ending == "countdown" ? .approved : .declined) else {
                        Issue.record("\(effect) \(authority) \(kind) \(destination) \(bits) renewed \(renewed) other goal \(otherGoal): \(shown) \(result)")
                        return
                    }
                    if ordinary { cards += 1 } else { choices += 1 }
                    if ordinary, result == .approved { sent += 1 }
                }
            } } } }
            await t.finish()
        }
    }
    print("EVIDENCE cards=\(cards) approved=\(sent) choices=\(choices)")
    #expect(cards == 21_504 && choices == 1_344 && sent == 5_376)
}


@MainActor @Test(arguments:[false,true])
func correctionAfterFocusPacket(_ repeatMistake:Bool) async throws {
    final class Sink: EventPoster {
        var clicks = [Int]()
        func post(_ e:OSEvent) { if e.kind == .mouseDown, let x = e.x { clicks.append(Int(x)) } }
    }
    let sink = Sink(), screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let t = Talk(poster:sink)
    defer { t.loop.stop() }
    t.loop.describeConfirmation = true
    let window = AXUIElementCreateApplication(1111)
    t.loop.activeWindow = { window }
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Workspace"},
        targetAt:{ point in ClickTarget(app:"Workspace",window:"Workspace",role:point.x == 20 ? "AXTextField" : "AXButton",
            label:point.x == 20 ? "Message Robin" : "Send",windowID:5) },
        messageField:{_ in true},focus:{("AXTextArea","Message Robin","Workspace")},draft:{"Update"})
    var timers = [Bool]()
    t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned t] _ in
        timers.append(t.loop.timedReview)
        t.clock.advance(.seconds(5))
        t.loop.reviewSource = "countdown"
        return true
    }
    t.dispatch = { act,approved in await bridge.run(act,confirmed:approved) }
    try await t.start()
    try await t.say("Send Robin the update")
    t.delegate("send")
    try await t.look("inspect")
    func step(_ name:String,x:Int) async throws {
        let id = "f_\(t.line.frames)"
        bridge.record(id:id,mapping:Mapping(shotW:100,shotH:100,display:screen))
        let raw = #"{"frame_id":"\#(id)","commands":[{"do":"click","x":\#(x),"y":40}],"review":"routine_send","send":{"kind":"message","authority":"ordinary","recipient":"Robin","body":"Update"}}"#
        try await t.plain(name,arguments:raw)
    }
    try await step("focus",x:20)
    // A click on the field, tagged as a send, is one ordinary countdown. It blocks nothing after it.
    #expect(timers == [true] && sink.clicks == [20])
    if repeatMistake { try await t.look("again"); try await step("repeated",x:20) }
    try await t.look("next")
    try await step("correct",x:70)
    #expect(timers == Array(repeating:true,count:repeatMistake ? 3 : 2))
    #expect(sink.clicks == (repeatMistake ? [20,20,70] : [20,70]))
    await t.finish()
}

// Cross a real Peer loss in the scripted service after an activation, with no receipt. Every later
// proposal gets its card, which says when the same message already went out. The user stops a
// repeat nobody asked for.
@MainActor @Test(arguments:["same","newRecipient","newBody","bothChanged","unknown","proposalOnly",
                           "repeat","repeatCancel","repeatChanged","repeatHidden","repeatTyped",
                           "repeatAuto","repeatPage","repeatDrop",
                           "repeatOpaque","repeatOpaqueTyped","repeatOpaqueCancel","repeatOpaqueAuto","repeatBeforeDrop"])
func renewedReviewUsesObservedEvidence(_ route:String) async throws {
    final class Sink: EventPoster {
        var clicks = 0
        func post(_ event:OSEvent) { if event.kind == .mouseDown { clicks += 1 } }
    }
    let sink = Sink(), t = Talk(poster:sink)
    defer { t.loop.stop() }
    t.loop.describeConfirmation = true
    let window = AXUIElementCreateApplication(1111)
    t.loop.activeWindow = { window }
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    try await t.start()
    var timers = [Bool](), warnings = [Bool]()
    func send(_ recipient:String,_ text:String,visible:Bool) async throws {
        t.line.legacyActions = false
        let retry = !timers.isEmpty && route.hasPrefix("repeat")
        let automatic = retry && ["repeatAuto","repeatPage","repeatOpaqueAuto"].contains(route)
        var stop = automatic || (retry && ["repeatCancel","repeatOpaqueCancel"].contains(route))
        if retry && ["repeatTyped","repeatOpaqueTyped"].contains(route) {
            try await t.loop.submit("Please send it again.",origin:window)
        } else if !automatic {
            if retry && route != "repeatBeforeDrop" { try await t.say("Please send the same message again.") }
            else if !retry { try await t.say("Send to \(recipient) the message \(text)") }
            if !retry || route != "repeatBeforeDrop" { t.delegate(retry ? "retry" : "task") }
        }
        if !automatic { try await t.look("check") }
        let b = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Workspace"},
            targetAt:{ _ in ClickTarget(app:"Workspace",window:"Inbox",role:"AXButton",label:route == "repeatPage" && retry ? "Send it again" : "Send",windowID:1) },
            messageField:{_ in visible},focus:{("AXTextArea",visible ? "Message to " + recipient : "","Inbox")},
            draft:{visible ? text : nil})
        t.decide = t.loop.reviewHandler(bridge:b,denyRisky:false) { [unowned t] card in
            warnings.append(card.contains("already posted"))
            timers.append(t.loop.timedReview)
            if stop {
                t.loop.reviewSource = "button"
                return false
            }
            t.clock.advance(.seconds(5))
            t.loop.reviewSource = "countdown"
            return true
        }
        t.dispatch = { [unowned t] act,approved in
            if let held = t.loop.guardEffect(act,approved:approved) { return held }
            let result = await b.run(act,confirmed:approved)
            t.loop.effectFinished(result)
            return result
        }
        let id = "f_\(t.line.frames)"
        b.record(id:id,mapping:Mapping(shotW:100,shotH:100,display:screen))
        let kind = retry ? "repeat" : "message"
        let raw = #"{"frame_id":"\#(id)","commands":[{"do":"click","x":20,"y":40}],"effect":"external","send":{"kind":"\#(kind)","authority":"ordinary","recipient":"\#(recipient)"\#(retry && route.hasPrefix("repeatOpaque") ? "" : #","body":"\#(text)""#)}}"#
        try await t.plain("commit",arguments:raw)
        if retry && ["repeat","repeatTyped","repeatCancel","repeatHidden","repeatOpaque","repeatOpaqueTyped","repeatOpaqueCancel"].contains(route) {
            // A second proposal on this instruction gets a card too. The user stops it.
            stop = true
            let decision = try #require(t.decide)
            #expect(await decision(raw) == .declined)
        }
    }
    try await send("Robin","Update",visible:true)
    try #require(sink.clicks == 1 && timers == [true])
    if route == "repeatBeforeDrop" { try await t.say("Please send the same message again.") }
    try await t.drop(owed:route == "repeatBeforeDrop")
    if route == "repeatBeforeDrop" {
        let asked = t.line.creates
        for _ in 0..<80 where t.line.creates == asked {
            t.clock.advance(.milliseconds(100))
            try await t.drain()
        }
        try #require(t.line.creates == asked + 1)
        #expect(t.line.messages.contains { $0.contains("Please send the same message again.") })
    }
    try #require(t.loop.ledger.uncertainNote() != nil)
    try await send(["newRecipient","proposalOnly","bothChanged","repeatChanged"].contains(route) ? "Lee" : "Robin",
                   ["newBody","bothChanged"].contains(route) ? "Schedule" : "Update",visible:!["unknown","proposalOnly","repeatHidden"].contains(route) && !route.hasPrefix("repeatOpaque"))
    // Another recipient or text is another message. Without a text to read or a body there is nothing to compare.
    let known = !["newRecipient","newBody","bothChanged","proposalOnly","repeatChanged"].contains(route) && !route.hasPrefix("repeatOpaque")
    if route.hasPrefix("repeat") {
        let deliveredAgain = ["repeat","repeatTyped","repeatDrop","repeatChanged","repeatHidden",
                              "repeatOpaque","repeatOpaqueTyped","repeatBeforeDrop"].contains(route)
        let more = ["repeat","repeatTyped","repeatCancel","repeatHidden","repeatOpaque","repeatOpaqueTyped","repeatOpaqueCancel"].contains(route) ? 1 : 0
        if route == "repeatDrop" {
            try await t.drop()
            // After a second connection loss the card still says so, and the user stops it.
            let b = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Workspace"},
                targetAt:{ _ in ClickTarget(app:"Workspace",window:"Inbox",role:"AXButton",label:"Send",windowID:1) },
                messageField:{_ in true},focus:{("AXTextArea","Message to Robin","Inbox")},
                draft:{"Update"})
            let id = "f_\(t.line.frames)"
            b.record(id:id,mapping:Mapping(shotW:100,shotH:100,display:screen))
            let raw = #"{"frame_id":"\#(id)","commands":[{"do":"click","x":20,"y":40}],"effect":"external","send":{"kind":"repeat","authority":"ordinary","recipient":"Robin","body":"Update"}}"#
            let result = await t.loop.review(raw,bridge:b,denyRisky:false) { card in
                #expect(t.loop.timedReview && card.contains("already posted"))
                t.loop.reviewSource = "button"
                return false
            }
            #expect(result == .declined)
        }
        #expect(timers == Array(repeating:true,count:2 + more))
        #expect(warnings == [false] + Array(repeating:known,count:1 + more))
        #expect(sink.clicks == (deliveredAgain ? 2 : 1))
        await t.finish()
        return
    }
    #expect(sink.clicks == 2 && timers == [true,true] && warnings == [false,known])
    await t.finish()
}

// Review shape at the service boundary, including a cancellation that races a different window
// becoming active while the card is being dismissed. Another window alone stops nothing.
@MainActor @Test(arguments:["click","wait","cancelWait","prefixClick","prefixKey","mixed","ambiguous","ordinaryExplicit","escape","window","both"])
func activationShapeAndRecheck(_ route:String) async throws {
    final class Sink: EventPoster {
        var events = 0
        func post(_ event:OSEvent) {
            if event.kind == .mouseDown || event.kind == .keyDown { events += 1 }
        }
    }
    let sink = Sink(), t = Talk(poster:sink)
    defer { t.loop.stop() }
    var win = AXUIElementCreateApplication(1111)
    t.loop.activeWindow = { win }
    t.loop.describeConfirmation = true
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let prefix = route.hasPrefix("prefix")
    let label = prefix ? "Allow" : route == "ambiguous" ? "Transfer" : "Send"
    let b = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Workspace"},
        targetAt:{_ in ClickTarget(app:"Workspace",window:"Workspace",role:"AXButton",label:label,windowID:5)},
        messageField:{_ in false},focus:{("AXButton",label,"Workspace")},draft:{nil})
    var cards = [Bool]()
    t.reviewExecutor.panelInput = { _ in true }
    b.clearPointers = { [unowned t] _ in
        if !cards.isEmpty && ["escape","both"].contains(route) {
            t.reviewExecutor.observe(ObservedInput(kind:.keyDown,keyCode:53,time:1))
        }
        return false
    }
    var decision: ToolBridge.Review?
    t.decide = { [unowned t] raw in
        let d = await t.loop.review(raw,bridge:b,denyRisky:false) { _ in
            cards.append(t.loop.timedReview)
            if ["window","both"].contains(route) { win = AXUIElementCreateApplication(2222) }
            t.loop.reviewSource = route == "cancelWait" ? "button" : t.loop.timedReview ? "countdown" : "button"
            return route != "cancelWait"
        }
        decision = d
        return d
    }
    t.dispatch = { act,approved in await b.run(act,confirmed:approved) }
    try await t.start()
    try await t.say("Use the requested control")
    t.delegate("task")
    try await t.look("inspect")
    let id = "f_\(t.line.frames)"
    b.record(id:id,mapping:Mapping(shotW:100,shotH:100,display:screen))
    let click:Object = ["do":"click","x":20,"y":40], wait:Object = ["do":"wait","ms":50]
    var steps = [click]
    if prefix { steps = [wait,route == "prefixKey" ? ["do":"key","chord":"return"] : click] }
    if route == "mixed" { steps.append(["do":"key","chord":"return"]) }
    if ["wait","cancelWait"].contains(route) { steps.append(wait) }
    let mode = prefix || route == "ordinaryExplicit" ? "explicit" : route == "ambiguous" ? "countdown" : "routine_send"
    var call:Object = ["frame_id":id,"commands":steps,"review":mode]
    if route == "ordinaryExplicit" {
        // The model declares a decision for a send. Its declaration is followed.
        call["send"] = ["kind":"message","authority":"ordinary","recipient":"Sky"]
    }
    try await t.plain("activate",arguments:String(decoding:try JSONSerialization.data(withJSONObject:call),as:UTF8.self))
    #expect(cards == [mode != "explicit"])
    let stopped = ["cancelWait","escape","both"].contains(route)
    #expect(sink.events == (stopped ? 0 : 1))                 // An approved batch ends at its press.
    if ["escape","both"].contains(route) { #expect(decision == .declined && t.brain.refusedCurrent) }
    if route == "window" { #expect(decision == .approved) }
    await t.finish()
}

@MainActor @Test(arguments:[false,true],["same","different","privateBody","ordinaryBody","missing","otherApp","display"])
func watchRevalidatesLateEvidence(renew:Bool,route:String) async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    defer { t.loop.stop() }
    try await t.start()
    try await t.loop.submit("When ready, send the report to Sam.")
    try await t.tasks(["op":"create","goal":"Report","send_to":"Sam"])
    try await t.tasks(["op":"wait","id":"t1","condition":"Report ready"])
    try await t.answer("Waiting.")
    if renew { try await t.drop() }
    t.clock.advance(.seconds(30))
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.loop.board.checked.count == 1)
    try await t.tasks(["op":"progress","id":"t1","note":"Ready"])
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    var field = "", text:String?, front:pid_t = 1, screens = [screen]
    let b = ToolBridge(executor:t.reviewExecutor,layout:{ screens },front:{front},appName:{"Board"},
        targetAt:{_ in ClickTarget(app:"Board",window:"Room",role:"AXButton",label:"Send",windowID:11)},
        messageField:{_ in true},focus:{("AXTextArea",field,"Room")},draft:{text})
    b.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let raw = #"{"frame_id":"f","commands":[{"do":"click","x":30,"y":40}],"review":"routine_send"}"#
    var timers = [Bool]()
    let outcome = await t.loop.review(raw,bridge:b,denyRisky:false) { _ in
        timers.append(t.loop.timedReview)
        switch route {
        case "same": field = "Message Sam"
        case "different": field = "Message Lee"
        case "privateBody": text = "My password is example"
        case "ordinaryBody": text = "All set"
        case "otherApp": front = 2
        case "display": screens[0].scale = 2
        default: break
        }
        t.clock.advance(.seconds(2))
        t.loop.reviewSource = "tab"
        return true
    }
    #expect(timers == [true])
    // What the field shows late and another app in front refuse nothing. A changed display does.
    #expect(outcome == (route == "display" ? .invalidated(.frame) : .approved))
    await t.finish()
}

@MainActor @Test(arguments:["K7","Δ9","次へ"],["payment","deletion","external","none","security","unknown","unexpected","missing"])
func contextualEffectAtActivation(label:String,effect:String) async throws {
    for yes in [false,true] {
        try await controlPacket(label,"",yes:yes,effect:effect)
    }
}

// Exercise the current wire contract end to end. The model's effect decides the path. The label
// never overrides it.
@MainActor @Test(arguments:["Pay","Delete","Authorize"],["external","none"])
func weakerEffectCannotOverrideObservedControl(label:String,effect:String) async throws {
    for yes in [false,true] {
        try await controlPacket(label,"",yes:yes,effect:effect)
    }
}

// Current-format typed requests, including the peer that replaces a dropped connection. The
// receiver keeps the original draft visible after submission. When the model proposes the same
// send again the user gets another card, stops it, and no second copy goes out.
@MainActor @Test(arguments:["click","return","clickFile","returnFile"],
                 ["details","observed","detailsAfterCancel","observedAfterCancel","detailsAfterSend","observedAfterSend"])
func typedSendJourney(route:String,peer:String) async throws {
    try await checkTypedSend(route:route,peer:peer,replayBeforeLook:peer.hasSuffix("AfterSend"))
}

// The same with a service that repeats its last packet before it inspects the result.
@MainActor @Test(arguments:["click","return","clickFile","returnFile"],
                 ["details","observed","detailsAfterCancel","observedAfterCancel"])
func typedSendBeforeLook(route:String,peer:String) async throws {
    try await checkTypedSend(route:route,peer:peer,replayBeforeLook:true)
}

// The same native button can be hit anywhere inside its bounds. Its
// surrounding window can be static, without an editable text field.
@MainActor @Test(arguments:[0,1,7],[false,true])
func repeatedReceiverClick(offset:Int,editor:Bool) async throws {
    try await checkTypedSend(route:"click",peer:"observed",replayBeforeLook:false,
                             offset:offset,editor:editor)
}

@MainActor private func checkTypedSend(route:String,peer:String,replayBeforeLook:Bool,
                                      offset:Int = 0,editor:Bool = true) async throws {
    final class Receiver: EventPoster {
        var body = "", file = ""
        var activations = 0
        var deliveries = [[String]]()
        func post(_ event:OSEvent) {
            if event.kind == .mouseDown || event.kind == .keyDown { activations += 1 }
            if (event.kind == .mouseUp && (80...87).contains(event.x ?? -1) && event.y == 70)
                || (event.kind == .keyDown && event.key == "return") {
                deliveries.append(["Sam",body,file])
            }
        }
    }
    let receiver = Receiver(), t = Talk(poster:receiver)
    defer { t.loop.stop() }
    let keyboard = route.hasPrefix("return"), attachment = route.hasSuffix("File")
    let details = peer.hasPrefix("details")
    let body = attachment || !editor ? "" : "See you at four."
    let file = attachment ? "Outline.pdf" : ""
    receiver.body = body
    receiver.file = file
    let expected = [["Sam",body,file]]
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let mapping = Mapping(shotW:100,shotH:100,display:screen)
    let window = AXUIElementCreateApplication(1111)
    t.loop.activeWindow = { window }
    t.loop.describeConfirmation = true
    var cards = [String]()
    var decisions = [ToolBridge.Review]()
    var dispatched = 0
    func connectReceiver() -> ToolBridge {
        t.line.legacyActions = false
        let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Studio"},
            targetAt:{ _ in ClickTarget(app:"Studio",window:"Draft",role:"AXButton",label:"Send",windowID:4) },
            messageField:{ _ in editor },
            focus:{ editor ? ("AXTextArea","Message to Sam","Draft") : ("AXWindow","","Draft") },
            draft:{editor ? receiver.body : nil})
        bridge.readAttachments = {
            receiver.file.isEmpty ? [] : [.init(label:receiver.file,fileName:receiver.file)]
        }
        t.loop.enableTakeover(t.brain,bridge:bridge)
        let review = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned t] card in
            cards.append(card)
            #expect(t.loop.timedReview && t.loop.reviewSeconds == 5)
            #expect(card.hasPrefix("Expected effect · External action\n"))
            #expect(card.contains(keyboard ? "Press return" : #""Send""#))
            if editor { #expect(card.contains(attachment ? file : body)) }
            #expect(receiver.activations == dispatched)
            // Tandem knows what it posted and puts it on the next card for the same message.
            if editor { #expect(card.contains("already posted") == (cards.count > 2)) }
            if cards.count != 2 {
                t.clock.advance(.seconds(2))
                t.loop.reviewSource = editor ? "button" : "escape"
                return false
            }
            t.clock.advance(.seconds(5))
            #expect(receiver.activations == 0 && dispatched == 0)
            t.loop.reviewSource = "countdown"
            return true
        }
        t.decide = { raw in
            let outcome = await review(raw)
            decisions.append(outcome)
            return outcome
        }
        t.dispatch = { [unowned t] act,approved in
            #expect(approved && act.effect == .external)
            #expect((act.send != nil) == details)
            if let held = t.loop.guardEffect(act,approved:approved) { return held }
            dispatched += 1
            let result = await bridge.run(act,confirmed:approved)
            t.loop.effectFinished(result)
            return result
        }
        return bridge
    }
    try await t.start()
    var bridge = connectReceiver()
    func proposal(_ name:String) async throws -> String {
        try await t.look("look_" + name)
        let id = "f_\(t.line.frames)"
        bridge.record(id:id,mapping:mapping)
        let command:Object = keyboard ? ["do":"key","chord":"return"] : ["do":"click","x":name == "retry" ? 80 + offset : 80,"y":70]
        var packet:Object = ["frame_id":id,"commands":[command],"effect":"external"]
        if details {
            var send:Object = ["authority":"ordinary","kind":attachment ? "attachment" : "message",
                               "recipient":"Sam","window_only":false]
            if !attachment { send["body"] = body }
            packet["send"] = send
        }
        let raw = String(decoding:try JSONSerialization.data(withJSONObject:packet),as:UTF8.self)
        try await t.plain(name,arguments:raw)
        return raw
    }

    let request = attachment ? "Send Sam only the attached Outline.pdf." : "Send Sam the draft that is open."
    try await t.loop.submit(editor ? request : "Click Send once in the open window.",origin:window)
    _ = try await proposal("cancel")
    try #require(decisions == [.declined] && cards.count == 1)
    #expect(receiver.activations == 0 && receiver.deliveries.isEmpty && dispatched == 0)
    try await t.answer("Cancelled.")
    if peer.hasSuffix("AfterCancel") {
        try await t.drop()
        bridge = connectReceiver()
    }
    let next = attachment ? "Go ahead and send that file to Sam now." : "Send that draft to Sam now."
    try await t.loop.submit(editor ? next : "Click Send now.",origin:window)
    let sent = try await proposal("submit")
    try #require(decisions == [.declined,.approved] && cards.count == 2)
    try #require(receiver.deliveries == expected && receiver.activations == 1 && dispatched == 1)

    // Lose the connection before acknowledgement, then replay with a new call
    // ID. Also retry against a fresh look so a stale frame cannot be the only guard.
    if peer.hasSuffix("AfterSend") {
        try await t.drop()
        bridge = connectReceiver()
        #expect(t.loop.ledger.uncertainNote() != nil)
    }
    if replayBeforeLook {
        try await t.plain("replay",arguments:sent)
        // The new connection never recorded the old picture, so that packet opens nothing.
        #expect(receiver.activations == 1 && cards.count == (peer.hasSuffix("AfterSend") ? 2 : 3))
    }
    let before = decisions.count, shown = cards.count + 1
    _ = try await proposal("retry")
    #expect(decisions.count == before + 1 && decisions.last == .declined)
    #expect(receiver.deliveries == expected && dispatched == 1 && cards.count == shown)
    // The answer carries Tandem's own record of the stopped card, whatever the model says.
    t.created("report")
    t.line.emit(["type":"response.output_text.done","response_id":"report","text":"I sent another copy."])
    t.line.emit(["type":"response.completed","response":["id":"report"]])
    try await t.until("report") { t.answers.count == 2 }
    try await t.drain()
    #expect(t.answers.count == 2 && t.answers.allSatisfy { $0.contains("Tandem's record: a card was shown") && $0.hasSuffix("The action did not run. 0 inputs were posted.") },"\(t.answers)")
    #expect(t.answers.last?.contains("I sent another copy.") == true)
    let creates = t.line.creates
    try await t.loop.submit("What is seven plus four?")
    try await t.answer("Eleven.")
    #expect(t.line.creates == creates + 1)
    #expect(t.answers.count == 3 && t.answers.last == "Eleven.","\(t.answers)")
    #expect(t.brain.idle)
    #expect(t.lines.count == (peer.contains("After") ? 2 : 1))
    #expect(t.lines.allSatisfy { !$0.legacyActions })
    #expect(cards.count == shown && receiver.activations == 1 && receiver.deliveries == expected)
    await t.finish()
}

// Sound or words under the card end nothing: it runs out and the action happens once. Escape (the
// sound cases) or the model's stop (the voice cases) ends the card. The next request gets its own.
@MainActor @Test(arguments:["sound","voice"],[false,true])
func interruptedExternalCountdown(source:String, reissue:Bool) async throws {
    try await interruptedTimer(source:source,reissue:reissue,message:false)
}

@MainActor @Test(arguments:["sound","voice"],[false,true])
func changedDetailDuringWithdrawal(source:String, reissue:Bool) async throws {
    try await interruptedTimer(source:source,reissue:reissue,message:true)
}

@MainActor private func interruptedTimer(source:String, reissue:Bool, message:Bool) async throws {
    final class Receiver: EventPoster {
        var presses = 0, deliveries = 0
        func post(_ event:OSEvent) {
            if event.kind == .mouseDown { presses += 1 }
            if event.kind == .mouseUp && event.x == 60 && event.y == 30 { deliveries += 1 }
        }
    }
    let receiver = Receiver(), t = Talk(poster:receiver)
    defer { t.loop.stop() }
    t.loop.describeConfirmation = true
    try await t.start()
    t.line.legacyActions = false
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Conference"},
        targetAt:{ _ in ClickTarget(app:"Conference",window:"Lobby",role:"AXButton",label:message ? "Send" : "Join session",windowID:4) },
        messageField:{ _ in false },focus:{ ("AXGroup","","Lobby") },draft:{nil})
    t.loop.enableTakeover(t.brain,bridge:bridge)
    var cards = 0
    t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned t] card in
        cards += 1
        // A request in a new turn gets its own five seconds.
        #expect(t.loop.timedReview && t.loop.reviewSeconds == 5)
        if message { #expect(card.contains("Hello")) }
        else { #expect(card.contains("External action") && card.contains("Join session")) }
        #expect(receiver.presses == 0)
        let start = t.clock.now
        t.clock.advance(.seconds(2))
        if cards == 1 {
            do {
                try await t.sound()
                if reissue, source == "voice" { try await t.modelStops("Cancel"," that") }
                else if source == "voice" { try await t.say("Cancel"," that") }
            } catch { Issue.record(error) }
            #expect(Task.isCancelled == (reissue && source == "voice"))
            if reissue {
                if source == "sound" { t.loop.reviewSource = "escape" }
                return false
            }
        }
        t.clock.advance(.seconds(3))
        #expect(t.clock.now - start == .seconds(5))
        t.loop.reviewSource = "countdown"
        return true
    }
    t.dispatch = { [unowned t] act,approved in
        #expect(approved && act.effect == .external && (act.send != nil) == message)
        if let held = t.loop.guardEffect(act,approved:approved) { return held }
        let result = await bridge.run(act,confirmed:approved)
        t.loop.effectFinished(result)
        return result
    }
    func attempt(_ id:String) async throws {
        let frame = "f_\(t.line.frames)"
        bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:screen))
        var packet:Object = ["frame_id":frame,"commands":[["do":"click","x":60,"y":30]],"effect":"external"]
        if message {
            // The control and screen are unchanged. Only the model prediction varies.
            packet["send"] = ["kind":"message","authority":"ordinary","window_only":false,
                              "recipient":"","body":id == "first" ? "Hello" : "Hello!"] as Object
            if reissue, id == "second", var send = packet["send"] as? Object { send["kind"] = "repeat"; packet["send"] = send }
        }
        let raw = try JSONSerialization.data(withJSONObject:packet)
        try await t.plain(id,arguments:String(decoding:raw,as:UTF8.self))
    }

    try await t.loop.submit(message ? "Send the sample." : "Join the session.")
    try await t.look("inspect")
    try await attempt("first")
    let once = reissue ? 0 : 1
    try #require(cards == 1 && t.allowed == once && receiver.presses == once && receiver.deliveries == once)
    // What was said under the card reaches the model with the result.
    if source == "voice" { #expect(t.line.sent.contains { String(describing:$0).contains("Cancel that") }) }
    try await t.answer(reissue ? "Cancelled." : "Done before your words arrived.")
    if reissue {
        try #require(t.brain.settled)
        t.clock.advance(.seconds(3))
        try await t.say(message ? "Please send it now." : "I changed my mind. Join the session now.")
        t.delegate("followUp")
        try await t.look("followUp")
        try await attempt("second")
    }
    #expect(cards == (reissue ? 2 : 1))
    #expect(t.allowed == 1 && receiver.presses == 1 && receiver.deliveries == 1)
    await t.finish()
}


// A receiver with a draft that Tandem can read, and one user who can end the first card with Escape or
// through the model's stop. Every later proposal gets a card of its own.
@MainActor final class Outbox: EventPoster {
    var to = "Robin", body = "Hello", posts = [[String]](), other = 0, typed = "", typing = true
    var onCommand: (() -> Void)?        // Once.
    var anonymous = false               // The field shows no recipient.
    var hidden = false                  // The field shows the recipient and no text.
    var neutral = false                 // Both buttons have names that say nothing about sending.
    var app = "Courier", pid: pid_t = 1, window = 4
    var role = "AXButton", subrole = "", opens = false      // What the second button shows about itself.
    var second: String?                                     // Its name, if it has another one.
    var focus: ToolBridge.Focus?                            // Instead of the usual field.
    var defaultButton = false                               // Return presses a button of the window.
    var fieldText: String?, nextFocus: ToolBridge.Focus?    // Its text, and what a click on a field or Command-L focuses.
    var editors = false, title = "Compose"                  // The draft's editor can be read again after the focus moves.
    var page: String?, frames = [String?]()                 // The web page behind the controls, and the pages in it.
    var onDown: (() -> Void)?, onMove: (() -> Void)?     // onMove once: after approval and before the press.
    var inTo = false                    // Focus is in a separate recipient field.
    var unpaired = false                // Send is not beside the focused field, as in the practice Mail.
    func post(_ event:OSEvent) {
        if event.kind == .mouseDown { onDown?() }
        if event.kind == .mouseMove, let hook = onMove { onMove = nil; hook() }
        if event.kind == .keyDown, event.keyCode == 55, let hook = onCommand { onCommand = nil; hook() }
        if event.kind == .keyDown && event.keyCode == 36 { posts.append([to,body]) }
        if event.kind == .keyDown && event.keyCode == 49 && focus?.role == "AXButton" { posts.append([to,body]) }
        if event.kind == .keyDown, event.text == " ", focus?.role == "AXButton" { posts.append([to,body]) }
        if event.kind == .keyDown, let text = event.text { if typing { body += text }; typed += text }
        if event.kind == .keyDown && event.keyCode == 37 || event.kind == .mouseUp && event.y == 70, let next = nextFocus { focus = next }
        guard event.kind == .mouseUp else { return }
        if event.y == 30 && (event.x == 60 || event.x == 80) { posts.append([to,body]) }
        else { other += 1 }
    }
}

@MainActor final class Withdrawal {
    let box = Outbox(), t: Talk, bridge: ToolBridge
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    var afterChoice: (() -> Void)?                     // Once, right after the choice and before the target check.
    var stopEvery = false                           // The user ends every later card with Escape.
    var cards = [String](), onFirstCard: (() -> Void)?
    var kind = "message"                            // What the model calls this send.
    var beforePress: (() async throws -> Void)?      // Once, after approval.
    // The form that holds the draft, and another window of the same app.
    let form = AXUIElementCreateApplication(getpid()), elsewhere = AXUIElementCreateSystemWide()
    var focusedWindow: AXUIElement
    private var calls = 0
    init(join:Bool = false,readable:Bool = true) {
        let box = box, screen = screen, readable = readable && !join
        focusedWindow = form
        t = Talk(poster:box)
        t.loop.describeConfirmation = true
        bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{box.pid},appName:{box.app},
            targetAt:{ point in
                if point.y != 30 { return ClickTarget(app:box.app,window:"Compose",role:"AXTextArea",label:"Notes",windowID:box.window) }
                let label = point.x == 80 && box.second != nil ? box.second! : box.neutral ? (point.x == 80 ? "Go" : "Done") : join ? "Join session" : point.x == 80 ? "Send now" : "Send"
                return ClickTarget(app:box.app,window:"Compose",role:point.x == 80 ? box.role : "AXButton",label:label,windowID:box.window)
            },
            messageField:{ _ in readable && box.focus == nil && !box.unpaired },focus:{ if box.inTo { return ("AXTextField","To","Compose") }; if let focus = box.focus { return focus }; return readable ? ("AXTextArea",box.anonymous ? "Message" : "Message " + box.to,"Compose") : ("AXGroup","","Compose") },
            draft:{ box.inTo ? box.to : readable && !box.hidden && box.focus == nil ? box.body : nil })
        let form = form
        bridge.readActivation = { _,_ in .init(window:form) }
        bridge.pressesPlainButton = { point,usesDefault in
            if let point { return point.y == 30 && DesktopSafety.plainButton(role:point.x == 80 ? box.role : "AXButton",subrole:box.subrole,opens:box.opens) }
            return usesDefault ? box.defaultButton : box.focus?.role == "AXButton"
        }
        bridge.readSites = { _ in box.page.flatMap { DesktopSafety.sites(page:$0,frames:box.frames) } }
        func own() -> DesktopSafety.EditorIdentity { .init(field:AXUIElementCreateApplication(3_301),window:form,title:box.title,document:"thread") }
        bridge.readEditor = {
            guard box.editors else { return nil }
            return box.focus == nil ? own() : .init(field:AXUIElementCreateApplication(3_302),window:form,title:box.title,document:"thread")
        }
        bridge.readText = { editor in
            if let editor { return box.editors && editor == own() && readable && !box.hidden ? box.body : nil }
            return box.focus != nil ? box.fieldText : readable && !box.hidden ? box.body : nil
        }
        bridge.windowAt = { [unowned self] point in
            .init(bounds:CGRect(x:0,y:0,width:100,height:100),number:4,element:point == nil ? focusedWindow : nil)
        }
    }
    func start(source:String,request:String = "Send Robin: Hello") async throws {
        try await t.start()
        t.line.legacyActions = false
        t.loop.enableTakeover(t.brain,bridge:bridge)
        t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned self] card in
            cards.append(card)
            if cards.count == 1 {
                t.clock.advance(.seconds(2))
                onFirstCard?()
                if beforePress != nil { t.loop.reviewSource = "countdown"; return true }
                do {
                    // Sound leaves the card open, so Escape ends it. "stop" is the model's own stop after a word.
                    if source == "sound" { try await t.sound(); #expect(!Task.isCancelled) }
                    if source == "stop" { try await t.modelStops("Wait") }
                } catch { Issue.record(error) }
                t.loop.reviewSource = source == "sound" ? "escape" : source
                return false
            }
            if stopEvery { t.clock.advance(.seconds(1)); t.loop.reviewSource = "escape"; return false }
            // A silent user. The countdown reaches its end and no key is pressed.
            t.clock.advance(.seconds(t.loop.reviewSeconds))
            t.loop.reviewSource = "countdown"
            afterChoice?(); afterChoice = nil
            return true
        }
        t.dispatch = { [unowned self] act,approved in
            if let held = t.loop.guardEffect(act,approved:approved) { return held }
            let ticket = t.reviewExecutor.generation
            if approved, let hook = beforePress { beforePress = nil; try? await hook() }
            let result = await bridge.run(act,ticket:ticket,confirmed:approved)
            t.loop.effectFinished(result)
            return result
        }
        try await t.loop.submit(request)
        try await t.look("inspect")
    }
    // One proposal through the model's own tool call. `asked`: the model says the user asked for it again.
    func propose(_ effect:String = "external",x:Int = 60,key:String? = nil,body:String? = nil,to:String? = nil,send:Bool = true,asked:Bool = false) async throws {
        calls += 1
        let frame = "f_\(t.line.frames)"
        bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:screen))
        let command:Object = key.map { ["do":"key","chord":$0] } ?? ["do":"click","x":x,"y":30]
        var packet:Object = ["frame_id":frame,"commands":[command],"effect":effect]
        if send { packet["send"] = ["kind":asked ? "repeat" : kind,"authority":"ordinary","window_only":false,"recipient":to ?? box.to,"body":body ?? box.body] as Object }
        try await t.plain("act\(calls)",arguments:String(decoding:JSONSerialization.data(withJSONObject:packet),as:UTF8.self))
    }
    // Any other batch, exactly as the model would send it.
    func act(_ effect:String,_ commands:[Object]) async throws {
        calls += 1
        let frame = "f_\(t.line.frames)"
        bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:screen))
        let packet:Object = ["frame_id":frame,"commands":commands,"effect":effect]
        try await t.plain("batch\(calls)",arguments:String(decoding:JSONSerialization.data(withJSONObject:packet),as:UTF8.self))
    }
    // Every word given to the model with a frame since the timer was cancelled.
    var delivered: String {
        t.lines.flatMap(\.sent).compactMap { $0["item"] as? Object }.flatMap { item in
            ((item["content"] as? [Object]) ?? []) + ((item["output"] as? [Object]) ?? [])
        }.compactMap { $0["text"] as? String }.compactMap {
            (try? JSONSerialization.jsonObject(with:Data($0.utf8)) as? Object)?["heard_since_timer"] as? String
        }.joined()
    }
    // Tandem's own edit, run as an ordinary local action.
    func edit(body:String? = nil,to:String? = nil) async throws {
        calls += 1
        let frame = "f_\(t.line.frames)"
        bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:screen))
        let packet:Object = ["frame_id":frame,"commands":[["do":"click","x":20,"y":70]],"effect":"none"]
        try await t.plain("edit\(calls)",arguments:String(decoding:JSONSerialization.data(withJSONObject:packet),as:UTF8.self))
        // An edit that never ran would make every later check meaningless.
        try #require(verdict.contains("succeeded"))
        if let body { box.body = body }
        if let to { box.to = to }
    }
    func answer(_ text:String) async throws {
        let before = t.answers.count
        calls += 1
        t.created("say\(calls)")
        t.line.emit(["type":"response.output_text.done","response_id":"say\(calls)","text":text])
        t.line.emit(["type":"response.completed","response":["id":"say\(calls)"]])
        try await t.until("answer") { t.answers.count > before }
        try await t.drain()
        try #require(t.answers.count == before + 1)
    }
    // What the model was told about its latest proposal.
    var verdict: String { t.line.sent.last { ($0["item"] as? Object)?["type"] as? String == "function_call_output" }.map { String(describing:$0) } ?? "" }
    // The cancelled call's own reply is usually still open when the words arrive.
    private var closed = false
    func turn(_ id:String,_ parts:String...) async throws {
        let closing = !closed && t.answers.isEmpty && t.line.owed > 0
        closed = true
        if closing { t.created("closing"); try await t.drain() }
        for part in parts { try await t.say(part) }
        if closing {
            t.line.emit(["type":"response.output_text.done","response_id":"closing","text":"Cancelled."])
            t.line.emit(["type":"response.completed","response":["id":"closing"]])
            try await t.drain()
        }
        t.delegate(id)
        try await t.look(id)
    }
}

// The user stopped the card. When the model proposes the same send again a new card opens, which the user
// stops too, and nothing goes out. Words the model has not heard yet ("earlyAnswer", "unheardEdit") hold
// nothing back.
@MainActor @Test(arguments:["sound","voice"],["sameTurn","severalTurns","earlyAnswer","returnKey","otherButton","relabelledNone","relabelledBatch","unheardEdit",
                                                       "reconnect","longWords","afterExpiry","hiddenElsewhere"])
func cancelledTimerStaysCancelled(source:String,route:String) async throws {
    // An unreadable draft leaves only the model's changed wording.
    let w = Withdrawal(join:route.hasPrefix("relabelled"),readable:!["returnKey","otherButton","hiddenElsewhere"].contains(route)), t = w.t
    defer { t.loop.stop() }
    let join = route.hasPrefix("relabelled")
    if route == "afterExpiry" {
        // The timer ran out, and the user types before the press.
        w.beforePress = { [unowned t] in _ = try await t.loop.steer("No, don't") }
    }
    try await w.start(source:source == "voice" ? "stop" : source,request:join ? "Join the session." : "Send Robin: Hello")
    try await w.propose(send:!join)
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    w.stopEvery = true
    switch route {
    case "severalTurns":
        // Live's own acknowledgements split one withdrawal into three requests.
        t.created("closing"); try await t.drain()
        try await t.say("No"); try await t.voice("Okay.")
        try await t.say("wait"); try await t.voice("Sure.")
        try await t.say("don't send it")
        t.line.emit(["type":"response.completed","response":["id":"closing"]])
        try await t.drain()
        t.delegate("three")
        try await t.look("three")
        try await w.propose()
    case "earlyAnswer":
        // The model closes the interrupted turn before the words arrive.
        try await w.answer("Timer interrupted.")
        try await t.say("No, don't")
        t.delegate("late")
        try await t.look("late")
        try await t.say(" send it")
        try await w.propose()
    case "returnKey":
        try await w.turn("one","No, don't send it")
        try await w.propose(key:"return",body:"Hello!")
    case "otherButton":
        try await w.turn("one","No, don't send it")
        try await w.propose(x:80,body:"Hello!")
    case "relabelledNone":
        try await w.turn("one","No, don't join")
        try await w.propose("none",send:false)
    case "relabelledBatch":
        // The same press hidden behind a harmless first step.
        try await w.turn("one","No, don't join")
        try await w.act("none",[["do":"key","chord":"tab"],["do":"click","x":60,"y":30]])
    case "reconnect":
        // The lost turn is over, but the user has said nothing new.
        try await w.turn("one","No, don't send it")
        try await t.drop(owed:true); try await t.drain()     // Unanswered, so the new connection asks once.
        t.line.legacyActions = false
        #expect(t.seeds.last?.last?.hasSuffix("No, don't send it") == true)
        try await t.look("again")
        try await w.propose()
    case "longWords":
        // 17,016 characters. The next connection reads every one of them.
        let words = String(repeating:"word ",count:920) + "Cancel the send." + String(repeating:"more ",count:2_480)
        try await w.turn("one",words)
        try await t.drop()
        t.line.legacyActions = false
        #expect(t.seeds.last?.joined().contains(words.trimmingCharacters(in:.whitespaces)) == true)
        try await t.look("again")
        try await w.propose()
    case "afterExpiry":
        try await t.loop.submit("What happened?")
        try await t.look("late")
        try await w.propose()
    case "hiddenElsewhere":
        // Typing in another window says nothing about this hidden draft.
        try await w.turn("one","No, don't send it")
        w.focusedWindow = w.elsewhere
        w.box.typing = false
        try await w.act("none",[["do":"type","text":"notes"]])
        try #require(w.box.typed == "notes")
        w.focusedWindow = w.form
        try await w.propose(body:"Hello!")
    case "unheardEdit":
        // The edit ran before any word of the interruption reached the model.
        try await w.turn("one","No,")
        try await w.edit(body:"Hello again")
        try await t.say(" don't send it")
        try await w.propose()
    default:
        try await w.turn("one","No, don't send it")
        try await w.propose()
    }
    // A send gets a second card, which the user stops too. A press the model calls local runs once.
    let posts = join ? [["Robin","Hello"]] : []
    #expect(w.cards.count == (join ? 1 : 2) && w.box.posts == posts, "\(w.verdict)")
    // The next ordinary question still works.
    try await w.answer("I didn't send it.")
    try await t.loop.submit("What is seven plus four?")
    try await w.answer("Eleven.")
    #expect(t.answers.last == "Eleven." && w.box.posts == posts)
    await t.finish()
}

// The same before any card: the model decided before these words came.
@MainActor @Test(arguments:[false,true]) func wordsBeforeTheFirstCard(send:Bool) async throws {
    let w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    if send { w.beforePress = {} }      // The first card runs out. Otherwise the user presses Escape on it.
    try await w.start(source:"escape")
    t.created("deciding"); try await t.drain()
    try await t.say(send ? "Thanks" : "Wait, don't")
    let frame = "f_\(t.line.frames)"
    w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:w.screen))
    let packet:Object = ["frame_id":frame,"commands":[["do":"click","x":60,"y":30]],"effect":"external",
                         "send":["kind":"message","authority":"ordinary","window_only":false,"recipient":"Robin","body":"Hello"]]
    t.line.emit(["type":"response.output_item.done","response_id":"deciding",
                 "item":["type":"function_call","name":"act","call_id":"early","arguments":String(decoding:try JSONSerialization.data(withJSONObject:packet),as:UTF8.self)]])
    t.line.emit(["type":"response.completed","response":["id":"deciding"]])
    try await t.drain()
    // The words end nothing. The proposal opens its card, and the model has the words with the result.
    #expect(w.cards.count == 1 && w.box.posts == (send ? [["Robin","Hello"]] : []))
    #expect(w.delivered.contains(send ? "Thanks" : "don't"))
    if !send {
        // Asked again, the next proposal has its own card and goes once.
        try await w.answer("Not sent.")
        try await t.loop.submit("Send it after all")
        try await w.propose()
        #expect(w.cards.count == 2 && w.box.posts == [["Robin","Hello"]])
    }
    await t.finish()
}

// The owner's journey: "stop" at the countdown cancels that send only. The session and the draft stay, the
// closing review's own notice from macOS changes nothing, and a new recipient is sent once on its own timer.
@MainActor @Test(arguments:["sound","voice"]) func stopKeepsTheSessionAndDraftForAnotherRecipient(source:String) async throws {
    let w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:source == "voice" ? "stop" : source)
    try await w.propose()
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    let tap = UserInputTap()
    tap.executor = t.reviewExecutor
    tap.disabled(.tapDisabledByUserInput,filter:true)
    #expect(t.reviewExecutor.stopReason == nil)
    try await w.turn("stop","Stop")
    try await w.answer("Stopped. The draft is still here.")
    #expect(w.box.posts.isEmpty && w.box.to == "Robin" && w.box.body == "Hello")
    t.clock.advance(.seconds(3)); try await t.drain()
    try await w.turn("fix","Send it to Rae instead")
    try await w.edit(to:"Rae")
    try await t.look("ready")
    try await w.propose()
    #expect(w.cards.count == 2 && w.box.posts == [["Rae","Hello"]])
    withExtendedLifetime(tap) {}
    await t.finish()
}

@MainActor @Test(arguments:["sound","voice"],["body","recipient","splitWords","typed","freshRequest",
                                                       "sameReply","typedSuffix","hiddenTyped","moreWords","reconnect"])
func spokenCorrectionGetsItsOwnTimer(source:String,route:String) async throws {
    let w = Withdrawal(readable:route != "hiddenTyped"), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:source == "voice" ? "stop" : source)
    try await w.propose()
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    var expected = ["Robin","Hello Bob"]
    // The same message again, or a draft Swift cannot read: the model says the user asked.
    let asked = ["freshRequest","moreWords","reconnect","hiddenTyped"].contains(route)
    switch route {
    case "recipient":
        try await w.turn("fix","No, send it to Rae instead")
        t.clock.advance(.seconds(2)); try await t.drain()
        try await w.edit(to:"Rae")
        expected = ["Rae","Hello"]
    case "splitWords":
        try await w.turn("fix","No,"," make it"," Hello Bob")
        t.clock.advance(.seconds(2)); try await t.drain()
        try await w.edit(body:"Hello Bob")
    case "typed":
        try await t.loop.submit("Make it Hello Bob, then send it.")
        try await t.look("fix")
        try await w.edit(body:"Hello Bob")
    case "freshRequest":
        try await w.turn("stop","No, stop")
        try await w.answer("Stopped.")
        t.clock.advance(.seconds(3)); try await t.drain()
        try await w.turn("fix","Send it now please")
        expected = ["Robin","Hello"]
    case "sameReply":
        // The words join the reply that is already running. No new turn starts.
        try await t.say("No, make it Hello Bob")
        try await t.look("fix")
        #expect(t.line.owed > 0,"the look was lost and nobody asks again")     // WORD RULE
        try await w.edit(body:"Hello Bob")
    case "typedSuffix":
        // Tandem adds the missing word itself, without describing a send.
        try await w.turn("fix","No, make it Hello Bob")
        try await w.act("none",[["do":"type","text":" Bob"]])
        try #require(w.box.body == "Hello Bob")
    case "hiddenTyped":
        try await w.turn("fix","No, make it Hello Bob")
        try await w.act("none",[["do":"type","text":" Bob"]])
        try #require(w.box.body == "Hello Bob")
        // One breath, and Swift cannot read the draft. That holds nothing.
    case "moreWords":
        // The answer to the first word finishes while the rest is still coming.
        try await w.turn("stop","No")
        try await w.answer("Okay.")
        try await w.turn("fix","send it now please")
        expected = ["Robin","Hello"]
    case "reconnect":
        try await w.turn("stop","No, stop")
        try await t.drop()
        t.line.legacyActions = false
        try await w.turn("fix","Send it now please")
        expected = ["Robin","Hello"]
    default:
        try await w.turn("fix","No, make it Hello Bob")
        t.clock.advance(.seconds(2)); try await t.drain()
        try await w.edit(body:"Hello Bob")
    }
    try await t.look("ready")
    try await w.propose(asked:asked)
    #expect(w.cards.count == 2)
    #expect(w.box.posts == [expected])
    // Another proposal of the same message has its own card. The user stops it.
    try await t.look("after")
    w.stopEvery = true
    try await w.propose(asked:asked)
    #expect(w.cards.count == 3 && w.box.posts == [expected])
    try await w.answer("Sent once.")
    try await t.loop.submit("What is seven plus four?")
    try await w.answer("Eleven.")
    #expect(t.answers.last == "Eleven." && w.box.posts == [expected])
    await t.finish()
}


private extension Talk {
    // Speech began under an open card. It may never become words.
    func sound() async throws {
        marks += 1
        line.emit(["type":"input_audio_buffer.speech_started","event_id":"sound\(marks)"])
        try await drain()
    }
    // The user speaks under an open card and the model answers those words with its stop. Call this from
    // the card's own closure. It returns once the card has been told to close.
    func modelStops(_ words: String...) async throws {
        for word in words { try await say(word) }
        marks += 1
        let id = "halt\(marks)"
        delegate(id)
        created(id)
        line.emit(["type":"response.output_item.done","response_id":id,
                   "item":["type":"function_call","name":"stop","arguments":"{}","call_id":id]])
        line.emit(["type":"response.completed","response":["id":id]])
        try await until("the model's stop") { Task.isCancelled }
    }
    // The words of the stop, and the end of that turn.
    func stopHeard() async throws {
        try await say("Stop")
        let before = answers.count
        for n in 0..<3 where answers.count == before {
            let rejected = line.count("completion_rejected")
            created("stopped\(n)")
            line.emit(["type":"response.output_text.done","response_id":"stopped\(n)","text":"Stopped."])
            line.emit(["type":"response.completed","response":["id":"stopped\(n)"]])
            try await until("the stop is answered") { answers.count > before || line.count("completion_rejected") > rejected }
            try await drain()
        }
        try #require(answers.count == before + 1)
    }
}

// The user stopped this message. When the model proposes it again it gets a new card, whatever
// arrived in between, and the user can stop that one too. A press the model calls local work runs.
@MainActor @Test(arguments:["sound","voice"],["lateWords","split","typedNo","lostBeforeWords","noiseThenSend","sendNow","tabTwice","afterOtherSend","relabelledLater",
                                              "relabelled","tabThenReturn","hiddenOtherField"])
func stoppedMessageWaitsForTab(source:String,route:String) async throws {
    let join = ["relabelled","relabelledLater","tabThenReturn"].contains(route)
    let w = Withdrawal(join:join,readable:route != "hiddenOtherField"), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:source == "voice" ? "stop" : source,request:join ? "Join the session." : "Send Robin: Hello")
    try await w.propose(send:!join)
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    var posts = [[String]](), wanted = false
    switch route {
    case "split":
        try await w.turn("one","No")
        try await w.answer("Okay.")
        try await w.turn("two","don't send it")
    case "typedNo":
        try await w.answer("Timer interrupted.")
        try await t.loop.submit("Don't send it")
        try await t.look("typed")
    case "lostBeforeWords":
        // The word that came before the model's stop has no response yet. The new connection asks for one.
        try await t.drop(owed:source == "voice")
        t.line.legacyActions = false
        try await w.turn("one","No, don't send it")
    case "noiseThenSend":
        // The first card was ended. Then the user asks for the send.
        try await w.answer("Timer interrupted.")
        try await w.turn("one","Send it")
        wanted = true
    case "sendNow":
        try await w.turn("stop","Stop"); try await w.answer("Stopped.")
        t.clock.advance(.seconds(3)); try await t.drain()
        try await w.turn("one","Send it now please")
        wanted = true
    case "tabTwice":
        // The model offers it twice.
        try await w.answer("Timer interrupted.")
        try await w.turn("one","No, don't send it")
        w.stopEvery = true
        try await w.propose()
        #expect(w.cards.count == 2 && w.box.posts.isEmpty)
        try await w.answer("Stopped.")
        try await w.turn("two","I said no")
    case "afterOtherSend":
        // A different message keeps its ordinary timer and is delivered.
        try await w.answer("Stopped.")
        try await w.turn("one","Tell Rae hi")
        try await w.edit(body:"Hi",to:"Rae")
        try await w.propose()
        posts = [["Rae","Hi"]]
        #expect(w.box.posts == posts)
        try await w.answer("Sent.")
        try await w.turn("two","Thanks")
        try await w.edit(body:"Hello",to:"Robin")
    case "relabelledLater":
        try await w.turn("stop","Stop"); try await w.answer("Stopped.")
        t.clock.advance(.seconds(3)); try await t.drain()
        try await w.turn("one","Tell Rae hi")
        try await w.edit(body:"Hi",to:"Rae")
        try await w.propose(x:80,to:"Rae",asked:true)
        posts = [["Rae","Hi"]]
        #expect(w.cards.count == 2 && w.box.posts == posts)
        try await w.answer("Done.")
        try await w.turn("two","Thanks")
    case "relabelled","tabThenReturn":
        try await w.answer("Timer interrupted.")
        try await w.turn("one","No, don't join")
    case "hiddenOtherField":
        // Typing somewhere in this window does not prove the draft changed.
        try await w.turn("one","No, don't send it")
        w.box.typing = false
        try await w.act("none",[["do":"type","text":"call Rae"]])
        try #require(w.box.typed == "call Rae")
    default:
        try await w.answer("Timer interrupted.")
        try await w.turn("one","No, don't send it")
    }
    #expect(!t.brain.since.missing)
    let cards = w.cards.count, local = join
    w.stopEvery = !wanted
    if route.hasPrefix("relabelled") { try await w.propose("none",send:false) }
    else if route == "tabThenReturn" { try await w.act("none",[["do":"key","chord":"tab"],["do":"key","chord":"return"]]) }
    else { try await w.propose(body:route == "hiddenOtherField" ? "Hello!" : nil,asked:["noiseThenSend","sendNow"].contains(route)) }
    if wanted || local { posts.append([w.box.to,w.box.body]) }
    #expect(w.cards.count == cards + (local ? 0 : 1) && w.box.posts == posts,"\(w.verdict)")
    try await w.answer("Done.")
    try await t.loop.submit("What is seven plus four?")
    try await w.answer("Eleven.")
    #expect(t.answers.last == "Eleven." && w.box.posts == posts)
    await t.finish()
}

// An approval allows one press. If that press never happens nothing is posted, and the next request
// for the message gets its own card and its own press at once.
@MainActor @Test(arguments:["draft","escape","stale","words","dropped","chord","otherPress","pressed"])
func aTabSettlesOnlyARealPress(route:String) async throws {
    let w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:"escape")
    try await w.propose()
    try await w.turn("stop","Stop"); try await w.answer("Stopped.")
    t.clock.advance(.seconds(3)); try await t.drain()
    try await w.turn("one","Send it now")
    switch route {
    case "draft": w.afterChoice = { w.box.body = "Hallo" }
    case "escape":
        w.afterChoice = {
            t.reviewExecutor.panelInput = { _ in true }
            t.reviewExecutor.observe(ObservedInput(kind:.keyDown,keyCode:53,time:1))
        }
    case "stale","dropped": w.beforePress = { w.bridge.requireNewFrame() }      // The press is refused as out of date.
    case "words": w.beforePress = { _ = try await t.loop.steer("No, don't") }
    case "otherPress":
        // Not possible through the bridge. Even so, only the approved press may settle the stop.
        w.beforePress = {
            try await t.reviewExecutor.execute(.click(x:20,y:70,button:.left,count:1),mapping:Mapping(shotW:100,shotH:100,display:w.screen),ticket:t.reviewExecutor.generation)
            w.bridge.requireNewFrame()
        }
    case "chord": w.box.onCommand = { w.bridge.requireNewFrame() }              // Command is down. Return never follows.
    default: break
    }
    try await w.propose(key:route == "chord" ? "cmd+return" : nil,asked:true)
    #expect(w.cards.count == 2 && w.box.posts == (route == "pressed" ? [["Robin","Hello"]] : route == "draft" ? [["Robin","Hallo"]] : []))
    if route == "escape" { #expect(t.reviewExecutor.reviewEscapePressed) }
    t.reviewExecutor.panelInput = nil
    w.box.body = "Hello"
    if route == "dropped" { try await t.drop(); t.line.legacyActions = false }
    // The next request for the same message. The user stays silent.
    try await t.loop.submit("What about the message to Robin?")
    try await t.look("next")
    let cards = w.cards.count, posts = w.box.posts
    try await w.propose()
    #expect(w.cards.count == cards + 1 && w.box.posts == posts + [["Robin","Hello"]],"\(w.verdict)")
    await t.finish()
}

// Thirty-three messages in a row, each stopped on its card. The next proposal of the first one gets a
// card as well, and nothing goes out while the user stops them.
@MainActor @Test(arguments:[false,true]) func everyStoppedMessageIsRemembered(same:Bool) async throws {
    let w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:"escape")
    try await w.propose()
    try await w.answer("Timer interrupted.")
    w.stopEvery = true
    for n in 1...33 {
        // The draft differs each time, so each is its own message. A long
        // history renews the connection on the way, as in a real session.
        w.box.body = same ? "Later" : "Later \(n)"
        if n % 12 == 0 { try await t.drop(); t.line.legacyActions = false }
        try await t.loop.submit("Message \(n)")
        try await t.look("look\(n)")
        try await w.propose(asked:same)
        try await w.answer("Timer interrupted.")
    }
    #expect(w.cards.count == 34 && w.box.posts.isEmpty)
    try await t.loop.submit("What was the first one?")
    try await t.look("first")
    w.box.body = "Hello"
    try await w.propose()
    #expect(w.cards.count == 35 && w.cards.last?.contains("Hello") == true && w.box.posts.isEmpty)
    w.stopEvery = false
    try await t.loop.submit("Send that one after all.")
    try await t.look("after")
    try await w.propose()
    #expect(w.cards.count == 36 && w.box.posts.map(\.last) == ["Hello"])
    await t.finish()
}

// The receiver shows no text. After a stop the next proposal gets its card and one press, whichever
// button, wording, person or window it names and whether or not another send went out before it.
@MainActor @Test(arguments:["click","return","otherButton","typed","typedInTwo","search","backToOld","userClick","sameWording",
                            "wrongFirstWording","newWindow","unknownWindow","personRead","samePersonRead","sameWordsOtherName","sameWordsPeriod","noWords"],[false,true])
func newWordingAloneKeepsTheStop(route:String,sentAnother:Bool) async throws {
    let person = route.hasSuffix("ersonRead")
    let w = Withdrawal(readable:person), t = w.t
    defer { t.loop.stop() }
    w.box.hidden = person
    let key = route == "return" ? "return" : nil
    try await w.start(source:"escape")
    // The card can only show the model's reading of a hidden draft, here a wrong one.
    try await w.propose(key:key,body:route == "wrongFirstWording" ? "Hi" : "Hello")
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("Use the other button")
    try await t.look("other")
    if sentAnother {
        try await w.propose(x:80,body:"Something else",asked:true)
        try #require(w.box.posts.count == 1)
        try await w.answer("Sent.")
        try await t.loop.submit("Thanks")
        try await t.look("thanks")
    }
    let sent = w.box.posts
    let wording = ["sameWording","sameWordsOtherName","wrongFirstWording"].contains(route) ? "Hello" : route == "sameWordsPeriod" ? "hello." : route == "noWords" ? "" : "A completely new wording"
    func type(_ text:String,click:Bool = true) async throws {
        try await w.act("none",(click ? [["do":"click","x":20,"y":70]] : []) + [["do":"type","text":text]])
        try #require(w.verdict.contains("succeeded"))
        try await t.look("typed" + text.prefix(3))
    }
    switch route {
    case "typed","sameWording","wrongFirstWording": try await type(wording)
    case "typedInTwo": try await type("A completely"); try await type(" new wording",click:false)
    case "search": try await type("Robin")
    case "backToOld":
        // The new text was typed, and then Tandem opened the old draft.
        try await type(wording)
        try await w.act("none",[["do":"click","x":20,"y":70]])
        try await t.look("old")
    case "userClick":
        try await type(wording)
        t.reviewExecutor.panelInput = nil
        t.loop.onPause = { _ in }
        t.reviewExecutor.observe(ObservedInput(kind:.mouseDown,time:7))
        #expect(throws:(any Error).self) { try t.loop.checkInput() }        // The user took over.
        try #require(t.loop.resume(control:.bubble))
        try await t.loop.submit("Send it")
        try await t.look("mine")
    case "newWindow","unknownWindow":
        // The app closed the form and opened the same draft in another window.
        let next = route == "newWindow" ? w.elsewhere : nil
        w.bridge.readActivation = { _,_ in .init(window:next) }
    case "personRead": w.box.to = "Rae"
    default: break
    }
    let cards = w.cards.count
    try await w.propose(x:route == "otherButton" ? 80 : 60,key:key,body:wording,to:route == "sameWordsOtherName" ? "Robin Lee" : nil)
    #expect(w.cards.count == cards + 1 && w.box.posts.count == sent.count + 1,"\(w.verdict)")
    if route == "personRead" { #expect(w.cards.last?.contains("Rae") == true) }
    await t.finish()
}

// The model can call the press of a second button an ordinary action, before or after
// the stop. "Use the other button" is a new request, so each gets one ordinary card. A send
// also needs the model to say that the user asked.
@MainActor @Test(arguments:["second","secondHidden","sameButton","otherWindow","firstMislabelled","firstMislabelledThenSend","firstMislabelledOtherWindow",
                            "otherEditor","sameEditor","sameEditorUnchanged","otherApp","nextSend","join","joinOtherWindow"])
func aSecondControlWaitsForTab(route:String) async throws {
    let join = route.hasPrefix("join"), first = route.hasPrefix("first")
    let w = Withdrawal(join:join,readable:route != "secondHidden"), t = w.t
    defer { t.loop.stop() }
    func editor(_ n:pid_t) -> DesktopSafety.EditorIdentity {
        .init(field:AXUIElementCreateApplication(n),window:w.form,title:"Compose",document:"thread")
    }
    if route.contains("Editor") { let old = editor(3_301); w.bridge.readEditor = { old } }
    if first { w.box.neutral = true }
    try await w.start(source:"escape")
    try await w.propose(send:!join && !first)
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("Use the other button")
    try await t.look("later")
    w.box.neutral = route != "nextSend" && route != "firstMislabelledThenSend"
    var x = 80, send = false
    switch route {
    case "sameButton": x = 60
    case "otherWindow","firstMislabelledOtherWindow","joinOtherWindow":
        w.box.window = 5; let next = w.elsewhere
        w.bridge.readActivation = { _,_ in .init(window:next) }
    case "firstMislabelledThenSend": send = true
    case "otherEditor": w.box.body = "See you"; let next = editor(3_302); w.bridge.readEditor = { next }
    case "sameEditor": w.box.body = "See you"
    case "otherApp":
        w.box.app = "Meeting"; w.box.pid = 2; w.box.window = 9; let next = w.elsewhere
        w.bridge.readActivation = { _,_ in .init(window:next) }
        try await t.look("elsewhere")
    case "nextSend": w.box.body = "See you"; send = true
    default: break
    }
    try await w.propose(x:x,send:send,asked:route == "firstMislabelledThenSend")
    #expect(!w.verdict.contains("interrupted") && w.cards.count == 2, "\(w.verdict)")
    #expect(w.box.posts.count == 1)
    await t.finish()
}

// The editor hides its text, and the model calls the press of a second, neutrally named
// button local work. That is the model's decision: the press runs at once, without a card.
@MainActor @Test(arguments:["send","join"]) func aLocalLabelCannotSendAStoppedMessage(stopped:String) async throws {
    let join = stopped == "join", w = Withdrawal(join:join,readable:false), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:"escape",request:join ? "Join the session." : "Send Robin: Hello")
    try await w.propose(send:!join)
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("What is next?")
    try await t.look("next")
    w.box.neutral = true
    try await w.propose("none",x:80,send:false)
    #expect(w.box.posts.count == 1 && w.cards.count == 1,"\(w.verdict)")
    await t.finish()
}

// After a stop a press that the model calls local work runs at once, by button, key or batch. The next
// one that it calls external gets the ordinary card. The field can also name the person and hide the text.
@MainActor @Test(arguments:["send","join","addressed","space","return","defaultButton","batch","grouped"])
func aPlainButtonNeedsTabAfterAHiddenStop(route:String) async throws {
    let join = route == "join", w = Withdrawal(join:join,readable:route == "addressed"), t = w.t
    defer { t.loop.stop() }
    w.box.hidden = true
    try await w.start(source:"escape",request:join ? "Join the session." : "Send Robin: Hello")
    try await w.propose(send:!join)
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("What is next?")
    try await t.look("next")
    w.box.neutral = true
    let key = ["space":"space","return":"return","defaultButton":"return"][route]
    if route == "defaultButton" { w.box.defaultButton = true; w.box.focus = ("AXTextField","Search","Compose") }
    else if key != nil { w.box.focus = ("AXButton","Go","Compose") }
    switch route {
    case "batch": try await w.act("none",[["do":"key","chord":"cmd+b"],["do":"click","x":80,"y":30]])
    case "grouped": try await w.act("none",[["do":"click","x":80,"y":30],["do":"click","x":60,"y":30]])
    default: try await w.propose("none",x:80,key:key,send:false)
    }
    let presses = route == "grouped" ? 2 : 1
    #expect(w.box.posts.count == presses && w.cards.count == 1 && w.verdict.contains("succeeded"),"\(w.verdict)")
    if key == nil {
        try await w.answer("Pressed.")
        try await t.loop.submit("Press it"); try await t.look("press")
        try await w.propose(x:80,send:false)
        #expect(w.box.posts.count == presses + 1 && w.cards.count == 2, "\(w.verdict)")
    }
    await t.finish()
}

// Everything else keeps running with no card: controls that show a local effect, fields,
// typing, scrolling, shortcuts, another app, and every button when nothing is stopped.
@MainActor @Test(arguments:["toggle","switch","tab","opens","AXCheckBox","AXRadioButton","AXPopUpButton","AXMenuButton","AXMenuItem","AXTextField",
                            "field","rightClick","scroll","type","shortcut","returnInField","spaceInField","otherApp","joinOtherWindow","nothingStopped","sentByTab"])
func localWorkNeedsNoCardAfterAHiddenStop(route:String) async throws {
    let join = route == "joinOtherWindow", w = Withdrawal(join:join,readable:false), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:"escape",request:join ? "Join the session." : "Send Robin: Hello")
    var cards = 0, posts = 0
    if route != "nothingStopped" {
        try await w.propose(send:!join)
        try #require(w.cards.count == 1 && w.box.posts.isEmpty)
        try await w.answer("Timer interrupted.")
        cards = 1
    }
    try await t.loop.submit("Carry on"); try await t.look("next")
    if route == "sentByTab" {
        try await w.propose(asked:true)
        try #require(w.box.posts.count == 1)
        try await w.answer("Sent.")
        try await t.loop.submit("Carry on"); try await t.look("sent")
        cards = 2; posts = 1
    }
    w.box.neutral = true
    switch route {
    case "toggle": w.box.subrole = "AXToggle"
    case "switch": w.box.subrole = "AXSwitch"
    case "tab": w.box.subrole = "AXTabButton"
    case "opens": w.box.opens = true
    case _ where route.hasPrefix("AX"): w.box.role = route
    case "returnInField","spaceInField": w.box.focus = ("AXTextField","Search","Compose")
    case "otherApp","joinOtherWindow":
        if !join { w.box.app = "Postbox"; w.box.pid = 2 }
        w.box.window = 9; let next = w.elsewhere
        w.bridge.readActivation = { _,_ in .init(window:next) }
        try await t.look("elsewhere")
    default: break
    }
    switch route {
    case "field": try await w.act("none",[["do":"click","x":20,"y":70],["do":"type","text":"See you soon"]])
    case "rightClick": try await w.act("none",[["do":"click","x":80,"y":30,"button":"right"]]); posts += 1
    case "scroll": try await w.act("none",[["do":"scroll","x":20,"y":70,"dy":-3]])
    case "type": try await w.act("none",[["do":"type","text":"See you soon"]])
    case "shortcut": try await w.act("none",[["do":"key","chord":"cmd+b"]])
    case "returnInField": try await w.act("none",[["do":"key","chord":"return"]])
    case "spaceInField": try await w.act("none",[["do":"key","chord":"space"]])
    default: try await w.propose("none",x:80,send:false); posts += 1
    }
    #expect(w.verdict.contains("succeeded") && !w.verdict.contains("skipped"), "\(w.verdict)")
    #expect(w.cards.count == cards)
    if route != "returnInField" { #expect(w.box.posts.count == posts) }
    await t.finish()
}

// Swift read the stopped draft, and then the focus went to a search field. Losing sight of the
// draft holds nothing: a plain button runs, and an external press gets its card.
@MainActor @Test(arguments:["unread","sameText","reused","emptied","newWindow","neutralStopEdited"])
func aPlainButtonNeedsTabAfterTheFocusMoves(route:String) async throws {
    let first = route == "neutralStopEdited", w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    w.box.editors = route != "unread"; w.box.neutral = first
    try await w.start(source:"escape")
    try await w.propose(send:!first)
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("What is next?"); try await t.look("next")
    w.box.neutral = true; w.box.focus = ("AXTextField","Search","Compose")
    switch route {
    case "reused": w.box.title = "Another thread"; w.box.body = "See you"       // The app shows another draft in that field.
    case "emptied": w.box.body = ""                                             // Apps report this while they draw.
    case "neutralStopEdited": w.box.body = "See you"                            // The stopped press was never known to send this text.
    case "newWindow":
        w.box.window = 5; let next = w.elsewhere
        w.bridge.readActivation = { _,_ in .init(window:next) }
    default: break
    }
    try await w.propose("none",x:80,send:false)
    #expect(w.box.posts.count == 1 && w.cards.count == 1, "\(w.verdict)")
    try await w.answer("Pressed.")
    try await t.loop.submit("Press it"); try await t.look("press")
    try await w.propose(x:80,send:false)
    #expect(w.box.posts.count == 2 && w.cards.count == 2, "\(w.verdict)")
    await t.finish()
}

// Return and Space do whatever the focused element does. After a stop they still run once at once,
// also where Swift cannot name that element or it is an editor that may hold the stopped text.
@MainActor @Test(arguments:["AXGroup","","AXWebArea","AXUnknown","ownEditor","recreatedEditor","unreadEditor","sameLookingField","sameLookingLine","afterAnotherKey","afterAClick","shift"],
                 ["return","space","hidden"])
func aKeyNeedsTabWhereItsEffectIsUnknown(route:String,mode:String) async throws {
    let key = mode == "space" ? "space" : "return", editor = ["Editor","Field","Line"].contains(where:route.hasSuffix)
    if key == "space" && (editor || route == "shift") { return }        // Space in a text field types a space.
    if mode == "hidden" && ["ownEditor","recreatedEditor","sameLookingField"].contains(route) { return }
    let w = Withdrawal(readable:mode != "hidden"), t = w.t
    defer { t.loop.stop() }
    w.box.editors = editor
    // A field with no sign that it sends messages.
    if route == "sameLookingField" { w.box.anonymous = true }
    if route == "sameLookingLine" { w.box.focus = ("AXTextField","Line","Compose") }
    try await w.start(source:"escape")
    try await w.propose()
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("What is next?"); try await t.look("next")
    w.box.typing = false
    let unnamed:ToolBridge.Focus = ("AXGroup","","Compose")
    switch route {
    case "ownEditor": let own = w.bridge.readEditor?(); w.box.focus = ("AXTextArea","Body","Compose"); w.box.fieldText = "Hello"; w.bridge.readEditor = { own }
    case "recreatedEditor": w.box.focus = ("AXTextArea","Body","Compose"); w.box.fieldText = "Hello"
    case "unreadEditor": w.box.focus = ("AXTextArea","Body","Compose")
    case "sameLookingField": w.box.focus = ("AXTextArea","Message","Compose")
    case "afterAnotherKey","afterAClick": w.box.focus = ("AXTextField","Search","Compose"); w.box.nextFocus = unnamed
    case "sameLookingLine":                                                 // A new field, the same in all it shows.
        let next = DesktopSafety.EditorIdentity(field:AXUIElementCreateApplication(3_303),window:w.elsewhere,title:"Compose",document:"thread")
        w.bridge.readEditor = { next }
    case "shift": w.box.focus = unnamed
    default: w.box.focus = (route,"","Compose")
    }
    let press:Object = ["do":"key","chord":route == "shift" ? "shift+return" : key]
    switch route {
    case "afterAnotherKey": try await w.act("none",[["do":"key","chord":"cmd+l"],press])
    case "afterAClick": try await w.act("none",[["do":"click","x":20,"y":70],press])
    default: try await w.act("none",[press])
    }
    let sent = key == "return" ? 1 : 0          // In this window Return sends. Space on a group does nothing.
    #expect(w.box.posts.count == sent && w.cards.count == 1 && w.verdict.contains("succeeded"),"\(w.verdict)")
    if key == "return" && !route.hasPrefix("after") && route != "shift" {
        try await w.answer("Pressed.")
        try await t.loop.submit("Press it"); try await t.look("press")
        try await w.propose(key:key,send:false)
        #expect(w.box.posts.count == 2 && w.cards.count == 2, "\(w.verdict)")
    }
    await t.finish()
}

// The same user's ordinary work, with a readable or a hidden message stopped and with none.
@MainActor @Test(arguments:["search","searchAlone","addressBar","newLine","toggle","tab","menu","menuReturn","checkBoxSpace","scroll","launcher",
                            "otherSiteButton","otherSiteReturn","otherAppReturn"],["readable","hidden","nothingStopped"])
func ordinaryWorkNeedsNoCardAfterAStop(route:String,mode:String) async throws {
    let w = Withdrawal(readable:mode != "hidden"), t = w.t
    defer { t.loop.stop() }
    w.box.editors = true; w.box.page = "https://mail.example.com/"
    w.bridge.insertionCheck = { _ in { true } }
    try await w.start(source:"escape")
    if mode != "nothingStopped" {
        try await w.propose()
        try #require(w.cards.count == 1 && w.box.posts.isEmpty)
        try await w.answer("Timer interrupted.")
    }
    try await t.loop.submit("Carry on"); try await t.look("next")
    let cards = w.cards.count
    w.box.neutral = true; w.box.typing = false
    let enter:Object = ["do":"key","chord":"return"], find:Object = ["do":"type","text":"garden"]
    let page:ToolBridge.Focus = ("AXWebArea","","Compose"), field:ToolBridge.Focus = ("AXTextField","Search","Compose")
    w.box.focus = page
    switch route {
    case "search": w.box.nextFocus = field; try await w.act("none",[["do":"click","x":20,"y":70],find,enter])
    case "searchAlone": w.box.focus = field; w.box.fieldText = "garden"; try await w.act("none",[enter])
    case "addressBar": w.box.nextFocus = ("AXTextField","Address","Compose"); try await w.act("none",[["do":"key","chord":"cmd+l"],find,enter])
    case "newLine": w.box.focus = ("AXTextArea","Page","Compose"); w.box.fieldText = "Meeting notes"; try await w.act("none",[enter])
    case "toggle": w.box.subrole = "AXToggle"; try await w.propose("none",x:80,send:false)
    case "tab": w.box.subrole = "AXTabButton"; try await w.propose("none",x:80,send:false)
    case "menu": w.box.opens = true; try await w.propose("none",x:80,send:false)
    case "menuReturn": w.box.focus = ("AXMenuItem","Copy","Compose"); try await w.act("none",[enter])
    case "checkBoxSpace": w.box.focus = ("AXCheckBox","Done","Compose"); try await w.act("none",[["do":"key","chord":"space"]])
    case "launcher": try await w.act("none",[["do":"key","chord":"cmd+space"]])
    case "scroll": try await w.act("none",[["do":"scroll","x":20,"y":70,"dy":-3]])
    case "otherSiteButton": w.box.page = "https://www.shop.test/cart"; try await w.propose("none",x:80,send:false)
    case "otherSiteReturn": w.box.page = "https://www.shop.test/cart"; try await w.act("none",[enter])
    default:
        w.box.app = "Postbox"; w.box.pid = 2; w.box.window = 9; let next = w.elsewhere
        w.bridge.readActivation = { _,_ in .init(window:next) }
        try await t.look("elsewhere"); try await w.act("none",[enter])
    }
    #expect(w.verdict.contains("succeeded") && !w.verdict.contains("skipped") && !w.verdict.contains("failed"), "\(w.verdict)")
    #expect(w.cards.count == cards)
    await t.finish()
}

// The presses that wait after a stop are ordinary when nothing is stopped.
@MainActor @Test(arguments:["button","buttonAfterFocusMoved","AXGroup","","AXWebArea","editor"])
func unclearPressesRunWhenNothingIsStopped(route:String) async throws {
    let w = Withdrawal(readable:route == "buttonAfterFocusMoved"), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:"escape",request:"Carry on")
    w.box.neutral = true
    switch route {
    case "button": break
    case "buttonAfterFocusMoved": w.box.focus = ("AXTextField","Search","Compose")
    case "editor": w.box.focus = ("AXTextArea","Page","Compose")
    default: w.box.focus = (route,"","Compose")
    }
    if route.hasPrefix("button") { try await w.propose("none",x:80,send:false) }
    else { try await w.act("none",[["do":"key","chord":"return"]]) }
    #expect(w.verdict.contains("succeeded") && w.cards.isEmpty && w.box.posts.count == 1, "\(w.verdict)")
    await t.finish()
}

// Other text in the stopped draft's own editor is direct evidence. The corrected message and
// a message to someone else both get five seconds. So does any other text in an app that hides
// its drafts, once a send the user asked for has gone out there.
@MainActor @Test(arguments:["corrected","someoneElse","eased"]) func aDifferentMessageGetsItsFiveSeconds(route:String) async throws {
    let w = Withdrawal(readable:route != "eased"), t = w.t
    defer { t.loop.stop() }
    w.box.editors = route == "corrected"
    try await w.start(source:"escape")
    try await w.propose()
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("Change it"); try await t.look("next")
    switch route {
    case "corrected":
        w.box.body = "See you"
        // Even a plain button is free now, with the focus elsewhere.
        w.box.neutral = true; w.box.focus = ("AXTextField","Search","Compose")
        try await w.propose("none",x:80,send:false)
        #expect(w.verdict.contains("succeeded") && w.cards.count == 1 && w.box.posts.count == 1, "\(w.verdict)")
        w.box.posts = []; w.box.neutral = false; w.box.focus = nil
        try await t.look("back")
    case "someoneElse": w.box.to = "Rae"; w.box.body = "Lunch?"
    default:
        try await w.propose(body:"Something else",asked:true)
        try #require(w.box.posts.count == 1)
        try await w.answer("Sent.")
        try await t.loop.submit("And this"); try await t.look("this")
        w.box.posts = []
    }
    let cards = w.cards.count
    try await w.propose(body:route == "eased" ? "Later" : nil)
    #expect(w.cards.count == cards + 1 && w.box.posts.count == 1, "\(w.verdict)")
    await t.finish()
}

// Typing after a stop goes in complete, whatever has the focus. A typed space presses a focused
// button like the Space key.
@MainActor @Test(arguments:["button","buttonWords","buttonAfterAClick","buttonAfterTyping","stoppedControl","stoppedControlAfterAClick","unknownSpace",
                            "unknownWords","field","fieldSpace","namedControl","buttonNoSpace","buttonNothingStopped"],["readable","hidden"])
func typedTextNeverPressesAButton(route:String,mode:String) async throws {
    let join = route.hasPrefix("stopped"), w = Withdrawal(join:join,readable:mode == "readable"), t = w.t
    if join && mode == "readable" { return }
    defer { t.loop.stop() }
    w.bridge.insertionCheck = { _ in { true } }
    try await w.start(source:"escape",request:join ? "Join the session." : "Send Robin: Hello")
    if route != "buttonNothingStopped" {
        try await w.propose(send:!join)
        try #require(w.cards.count == 1 && w.box.posts.isEmpty)
        try await w.answer("Timer interrupted.")
    }
    try await t.loop.submit("Carry on"); try await t.look("next")
    w.box.neutral = true; w.box.typing = false
    let button:ToolBridge.Focus = ("AXButton","Go","Compose"), field:ToolBridge.Focus = ("AXTextField","Search","Compose")
    let into:Object = ["do":"click","x":20,"y":70], words:Object = ["do":"type","text":"See you"], space:Object = ["do":"type","text":" "]
    var batch = [words], typed = "See you"
    w.box.focus = button
    switch route {
    case "button": batch = [space]; typed = " "
    case "buttonWords": break
    case "buttonAfterAClick": w.box.focus = field; w.box.nextFocus = button; batch = [into,words]
    case "buttonAfterTyping": w.box.focus = field; w.box.nextFocus = button; batch = [words,["do":"key","chord":"cmd+l"],space]; typed = "See you "
    case "stoppedControl","stoppedControlAfterAClick":
        w.box.focus = route == "stoppedControl" ? ("AXButton","Join session","Compose") : field
        w.box.nextFocus = ("AXButton","Join session","Compose"); w.box.neutral = false
        if route != "stoppedControl" { batch = [into,words] }
    case "unknownSpace": w.box.focus = ("AXGroup","","Compose"); batch = [space]; typed = " "
    case "unknownWords": w.box.focus = ("AXGroup","","Compose")
    case "field": w.box.focus = field
    case "fieldSpace": w.box.focus = field; batch = [space]; typed = " "
    case "namedControl": w.box.focus = ("AXList","Files","Compose")
    case "buttonNoSpace": batch = [["do":"type","text":"See"]]; typed = "See"
    default: batch = [space]; typed = " "
    }
    try await w.act("none",batch)
    #expect(w.box.typed == typed, "\(w.verdict)")
    let presses = route.hasPrefix("button") && route != "buttonNoSpace" || join
    #expect(w.box.posts.count == (presses ? 1 : 0), "\(w.verdict)")
    #expect(w.verdict.contains("succeeded") && !w.verdict.contains("skipped") && !w.verdict.contains("failed"), "\(w.verdict)")
    #expect(w.cards.count == (route == "buttonNothingStopped" ? 0 : 1))
    await t.finish()
}

// What a press reaches can change after the batch was checked. The press runs all the same.
@MainActor @Test(arguments:["becomesPlain","becomesStopped","betweenClicks","staysMenu","nothingStopped"])
func aPressIsJudgedWhenItHappens(route:String) async throws {
    let join = route == "becomesStopped", w = Withdrawal(join:join), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:"escape",request:join ? "Join the session." : "Send Robin: Hello")
    if route != "nothingStopped" {
        try await w.propose(send:!join)
        try #require(w.cards.count == 1 && w.box.posts.isEmpty)
        try await w.answer("Timer interrupted.")
    }
    try await t.loop.submit("Carry on"); try await t.look("next")
    w.box.neutral = true; w.box.opens = true
    if !join { w.box.focus = ("AXTextField","Search","Compose") }
    var click:Object = ["do":"click","x":80,"y":30]
    var batch:[Object] = [["do":"key","chord":"cmd+b"]]
    switch route {
    case "becomesStopped": click["x"] = 60; w.box.onCommand = { w.box.neutral = false }
    case "betweenClicks":
        click["count"] = 2; batch = []
        w.box.onDown = { w.box.opens = false }
    case "staysMenu": break
    default: w.box.onCommand = { w.box.opens = false }
    }
    try await w.act("none",batch + [click])
    #expect(w.box.posts.count == (route == "betweenClicks" ? 2 : 1), "\(w.verdict)")
    #expect(w.cards.count == (route == "nothingStopped" ? 0 : 1) && w.verdict.contains("succeeded") && !w.verdict.contains("skipped"), "\(w.verdict)")
    await t.finish()
}

// After a stop on one site a button on another site runs once, whatever Tandem typed there since and
// whichever page shows at the press. An external press has its card.
@MainActor @Test(arguments:["typed","typedKey","pasted","undone","typedWithUnknownFocus","typedOnThirdSite","typedInAddressBar","typedOnTheMail","typedInAnotherApp",
                            "typedBeforeTheStop","stoppedAgain","editorOnPage","movedDuringCard","movedBeforePress","movedInBatch","fieldAppears"],["external","none"])
func anotherSiteIsCheckedUntilThePress(route:String,effect:String) async throws {
    if ["movedDuringCard","movedBeforePress","fieldAppears"].contains(route) && effect == "none" || route == "movedInBatch" && effect != "none" { return }
    let w = Withdrawal(readable:false), t = w.t
    defer { t.loop.stop() }
    let mail = "https://mail.example.com/", shop = "https://www.shop.test/cart"
    let field:ToolBridge.Focus = ("AXTextField","Search","Compose"), page:ToolBridge.Focus = ("AXWebArea","","Compose")
    w.box.page = mail; w.box.typing = false
    w.bridge.insertionCheck = { _ in { true } }
    try await w.start(source:"escape")
    func type(_ command:Object = ["do":"type","text":"Hello"],on site:String?,_ focus:ToolBridge.Focus) async throws {
        w.box.page = site; w.box.focus = focus
        try await w.act("none",[command])
        try #require(w.verdict.contains("succeeded") && !w.verdict.contains("skipped"), "\(w.verdict)")
        try await t.look("typed")
    }
    if route == "typedBeforeTheStop" { try await type(on:shop,field); w.box.page = mail; w.box.focus = nil }
    try await w.propose()
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("Carry on"); try await t.look("next")
    switch route {
    case "typed": try await type(on:shop,field)
    case "typedKey": try await type(["do":"key","chord":"h"],on:shop,field)
    case "pasted": try await type(["do":"key","chord":"cmd+v"],on:shop,field)
    case "undone": try await type(["do":"key","chord":"cmd+z"],on:shop,field)
    case "typedWithUnknownFocus": try await type(on:nil,("AXGroup","","Compose"))
    case "typedOnThirdSite": try await type(on:"https://news.test/",field)
    case "typedInAddressBar": try await type(on:nil,field)
    case "typedOnTheMail": try await type(on:mail,field)
    case "typedInAnotherApp":
        w.box.app = "Postbox"; w.box.pid = 2; w.box.window = 9
        try await t.look("postbox"); try await type(on:nil,("AXGroup","","Compose"))
        w.box.app = "Courier"; w.box.pid = 1; w.box.window = 4
        try await t.look("courier")
    case "stoppedAgain":
        // The same message is stopped again. What was typed after the first stop still counts.
        try await type(on:shop,field)
        w.box.page = mail; w.box.focus = nil; w.stopEvery = true
        try await w.propose(asked:true); w.stopEvery = false
        try #require(w.cards.count == 2)
        try await w.answer("Timer interrupted."); try await t.loop.submit("Go on"); try await t.look("on")
    default: break
    }
    w.box.page = shop; w.box.focus = route == "editorOnPage" ? ("AXTextArea","Page","Compose") : page; w.box.neutral = true
    let cards = w.cards.count
    var move = false
    switch route {
    case "movedDuringCard": w.afterChoice = { w.box.page = mail }
    case "movedBeforePress": w.beforePress = { w.box.page = mail }
    case "fieldAppears": w.beforePress = { w.box.focus = ("AXTextArea","Page","Compose") }
    case "movedInBatch": move = true; w.box.onCommand = { w.box.page = mail }
    default: break
    }
    if move { try await w.act(effect,[["do":"key","chord":"cmd+b"],["do":"click","x":80,"y":30]]) }
    else { try await w.propose(effect,x:80,send:false) }
    #expect(w.box.posts.count == 1 && w.verdict.contains("succeeded"), "\(w.verdict)")
    #expect(w.cards.count == cards + (effect == "external" ? 1 : 0))
    await t.finish()
}

// Numbers, this Mac's own name and names without a dot can all be one machine.
@MainActor @Test(arguments:["http://127.0.0.1:3000/","http://[::1]:3000/","https://10.1.2.3/","http://localhost:3000/","http://app.localhost/","http://localhost./","http://chat/","http://0x7f.1/"])
func anAddressThatCouldBeAnyMachineIsUnknown(address:String) {
    #expect(DesktopSafety.sites(page:address,frames:[]) == nil)
    #expect(DesktopSafety.sites(page:"https://shop.test/",frames:[address]) == nil)
    #expect(DesktopSafety.sites(page:"https://shop.test/",frames:[])?.count == 1)
    #expect(DesktopSafety.writesMessages(role:"AXTextArea",composer:false) && !DesktopSafety.writesMessages(role:"AXTextField",composer:false))
}

// With nothing stopped, ordinary work runs without a card, and an external press gets one.
@MainActor @Test func ordinaryWorkReadsNothingMore() async throws {
    let w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    w.bridge.insertionCheck = { _ in { true } }
    try await w.start(source:"escape",request:"Carry on")
    w.box.neutral = true; w.box.focus = ("AXTextField","Search","Compose")
    try await w.act("none",[["do":"key","chord":"cmd+l"],["do":"type","text":"See you"],["do":"key","chord":"return"]])
    try await t.look("next")
    try await w.propose("none",x:80,send:false)
    #expect(w.box.posts.count == 2 && w.cards.isEmpty, "\(w.verdict)")
    try await t.look("again")
    w.box.page = "https://www.shop.test/cart"
    try await w.propose(x:80,send:false)
    #expect(w.cards.count == 1)
    await t.finish()
}

// After a stop the corrected message gets its card. Whatever becomes of it, the next press the model
// calls local runs at once. The stopped words can be sent again with a card of their own. A press on Send
// that the model calls local has no card (control).
@MainActor @Test(arguments:["sent","sentThenEditorGone","sentThenReturn","sentThenOldWords","cancelled","refused","refusedThenOther","unposted","otherEditor","noEditor","sameWords","notASend",
                            "wordsBack","wordsInField","stoppedAgain","control"])
func aCorrectedMessageThatWentOutFreesOrdinaryWork(route:String) async throws {
    let w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    w.box.editors = route != "noEditor"
    try await w.start(source:"escape")
    try await w.propose()
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("Change it"); try await t.look("next")
    let own = w.bridge.readEditor, activation = w.bridge.readActivation
    if route != "sameWords" { w.box.body = "See you" }
    if route == "otherEditor" {
        let other = DesktopSafety.EditorIdentity(field:AXUIElementCreateApplication(3_304),window:w.elsewhere,title:"Compose",document:"other")
        w.bridge.readEditor = { other }
    }
    if route == "cancelled" { w.stopEvery = true }
    // The draft changes under the card or before the press. The press still runs once.
    if route.hasPrefix("refused") { w.bridge.readActivation = { if w.cards.count > 1 { w.box.body = "Changed" }; return activation($0,$1) } }
    if route == "unposted" { w.beforePress = { w.box.body = "Changed" } }
    if route == "sameWords" { w.box.to = "Rae" }
    if route == "notASend" { w.box.neutral = true; try await w.propose(x:80,send:false) } else { try await w.propose() }
    let posted = w.box.posts.count
    #expect(posted == (route == "cancelled" ? 0 : 1) && w.cards.count == 2, "\(w.verdict)")
    w.stopEvery = false; w.beforePress = nil
    w.bridge.readEditor = own; w.bridge.readActivation = activation
    if route == "refusedThenOther" {
        // Another approved press, with a Yes instead of a timer.
        w.box.neutral = true; try await t.look("other")
        try await w.propose("payment",x:80,send:false)
        try #require(w.box.posts.count == 2 && w.cards.count == 3, "\(w.verdict)")
        try await t.look("after")
    }
    w.box.body = ""
    try await w.answer("Done.")
    try await t.loop.submit("Write a new one"); try await t.look("new")
    if route == "stoppedAgain" {
        w.box.body = "Hello"; w.stopEvery = true
        try await w.propose(asked:true); w.stopEvery = false
        w.box.body = ""
        try await w.answer("Timer interrupted."); try await t.loop.submit("Go on"); try await t.look("on")
    }
    let cards = w.cards.count, before = w.box.posts.count
    if ["sentThenOldWords","control"].contains(route) {
        w.box.body = "Hello"; w.box.to = "Robin"
        if route == "control" { try await w.act("none",[["do":"click","x":60,"y":30]]) } else { try await w.propose() }
        // The click on Send has its card, declared or not.
        #expect(w.box.posts.count == before + 1 && w.cards.count == cards + 1, "\(w.verdict)")
        await t.finish(); return
    }
    w.box.neutral = true
    if route == "wordsBack" { w.box.body = "Hello" }
    w.box.focus = ["sentThenReturn"].contains(route) ? ("AXGroup","","Compose") : ("AXTextArea","Page","Compose")
    if route == "sentThenEditorGone" { w.box.editors = false }
    if route == "wordsInField" { w.box.fieldText = "Hello" }
    if ["sentThenReturn","wordsInField"].contains(route) { try await w.act("none",[["do":"key","chord":"return"]]) }
    else { try await w.propose("none",x:80,send:false) }
    #expect(w.box.posts.count == before + 1 && w.cards.count == cards && w.verdict.contains("succeeded"), "\(w.verdict)")
    await t.finish()
}

// The model can call any press a send. After a stop each one gets its card, and the next press that it
// calls local runs at once, whether or not the press before it really sent the draft.
@MainActor @Test(arguments:["bold","neutral","spaceInDraft","newLineInDraft","sendButton","return","stoppedControl"])
func onlyAPressThatSendsEndsTheHold(route:String) async throws {
    let w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    w.box.editors = true
    if route == "stoppedControl" { w.box.neutral = true }
    try await w.start(source:"escape")
    try await w.propose()
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("Change it"); try await t.look("next")
    w.box.body = "See you"
    switch route {
    case "bold": w.box.second = "Bold"; try await w.propose(x:80)
    case "neutral": w.box.neutral = true; try await w.propose(x:80)
    case "spaceInDraft": w.box.typing = false; try await w.propose(key:"space")
    case "newLineInDraft": try await w.propose(key:"shift+return")
    case "return": try await w.propose(key:"return")
    default: try await w.propose()
    }
    try #require(w.cards.count == 2 && w.verdict.contains("succeeded"), "\(w.verdict)")
    w.box.second = nil
    try await w.answer("Done.")
    try await t.loop.submit("Next"); try await t.look("later")
    // The draft can no longer be read.
    w.box.editors = false; w.box.neutral = true; w.box.focus = ("AXTextArea","Page","Compose")
    let posts = w.box.posts.count
    try await w.propose("none",x:80,send:false)
    #expect(w.box.posts.count == posts + 1 && w.cards.count == 2, "\(w.verdict)")
    await t.finish()
}

// Space with a modifier after a stop runs like any key the model calls local.
@MainActor @Test(arguments:["shift+space","alt+space"],["AXButton","AXWebArea"]) func spaceWithAModifierPressesAButton(chord:String,role:String) async throws {
    let w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:"escape")
    try await w.propose()
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("Carry on"); try await t.look("next")
    w.box.focus = (role,"Go","Compose")
    try await w.act("none",[["do":"key","chord":chord]])
    #expect(w.box.posts.count == (role == "AXButton" ? 1 : 0), "\(w.verdict)")
    #expect(w.cards.count == 1 && w.verdict.contains("succeeded") && !w.verdict.contains("skipped"), "\(w.verdict)")
    await t.finish()
}

// A browser is one app. After a stop in webmail a button on any page, there or elsewhere, runs once:
// with a card when the model calls it external, at once when it calls it local.
@MainActor @Test(arguments:["otherSiteSameWindow","otherSiteNewWindow","otherSiteThirdFrame","otherSiteBlankFrame","otherSiteAfterJoin",
                            "newWindow","newTab","sheet","popOut","relaunched","otherHostSameSite","sameSiteForm","otherPort",
                            "embedsTheMail","mailWasEmbedded","unknownFrame","unknownNow","unknownThen","localFile","composerThere","windowOnly","labelOnly",
                            "native","send","sendNoWords","sendOtherWords"],["timed","timedHidden","none"])
func aStopInOnePageLeavesOtherSitesAlone(route:String,mode:String) async throws {
    let timed = mode != "none", hidden = mode != "timed"
    if !timed && route.hasPrefix("send") { return }                 // A send always has a card.
    let join = route == "otherSiteAfterJoin", w = Withdrawal(join:join,readable:!hidden || route == "composerThere"), t = w.t
    defer { t.loop.stop() }
    let mail = "https://mail.example.com/u/0/#draft", shop = "https://www.shop.test/cart"
    w.box.hidden = hidden
    w.box.page = ["native","unknownThen"].contains(route) ? nil : route == "mailWasEmbedded" ? "https://portal.test/home" : mail
    if route == "mailWasEmbedded" { w.box.frames = [mail] }
    try await w.start(source:"escape",request:join ? "Join the session." : "Send Robin: Hello")
    try await w.propose(send:!join)
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("What is next?"); try await t.look("next")
    w.box.neutral = !route.hasPrefix("send")
    // The page Tandem works on now has no message field in focus.
    if !hidden { w.box.focus = ("AXGroup","","Page") }
    func newWindow() {
        w.box.window = 5; let next = w.elsewhere
        w.bridge.readActivation = { _,_ in .init(window:next) }
    }
    w.box.frames = []
    switch route {
    case "otherSiteSameWindow","otherSiteAfterJoin": w.box.page = shop
    case "otherSiteNewWindow": w.box.page = shop; newWindow()
    case "otherSiteThirdFrame": w.box.page = shop; w.box.frames = ["https://ads.test/slot"]
    case "otherSiteBlankFrame": w.box.page = shop; w.box.frames = ["about:blank"]
    case "newWindow","popOut": w.box.page = "https://mail.example.com/compose?popout=1"; newWindow()
    case "newTab": w.box.page = "https://mail.example.com/u/0/#drafts"
    case "sheet": w.box.page = nil; w.box.window = 6
    case "relaunched": w.box.pid = 7; newWindow(); try await t.look("relaunched")
    case "otherHostSameSite": w.box.page = "https://forms.example.com/new"; newWindow()
    case "sameSiteForm": w.box.page = "https://mail.example.com/settings"
    case "otherPort": w.box.page = "http://mail.example.com:8080/"
    case "embedsTheMail": w.box.page = shop; w.box.frames = ["https://ads.test/slot",mail]
    case "mailWasEmbedded": w.box.page = "https://mail.example.com/"
    case "unknownFrame": w.box.page = shop; w.box.frames = [nil]
    case "unknownNow": w.box.page = nil
    case "unknownThen": w.box.page = shop
    case "localFile": w.box.page = "file:///tmp/page.html"
    case "composerThere": w.box.page = shop; w.box.focus = nil; w.box.hidden = true
    case "windowOnly": newWindow()
    case "native": newWindow()
    case "send","sendNoWords","sendOtherWords": w.box.page = shop
    default: break
    }
    switch route {
    case "send","sendOtherWords": try await w.propose(x:80,body:route == "send" ? "Hello" : "Later")
    case "sendNoWords": w.box.focus = ("AXGroup","","Compose"); try await w.propose(x:80,send:false)
    default: try await w.propose(timed ? "external" : "none",x:80,send:false)
    }
    #expect(!w.verdict.contains("interrupted"), "\(w.verdict)")
    #expect(w.box.posts.count == 1 && w.cards.count == (timed ? 2 : 1), "\(w.verdict)")
    await t.finish()
}

// After a stop in an app that hides its drafts every later message gets its card and one press, also
// after a press that never happened, a send in another app or a second stop.
@MainActor @Test(arguments:["prevented","otherAppSame","stoppedAgain","secondButton","backAgain"])
func aTabEasesOnlyItsOwnApp(route:String) async throws {
    let w = Withdrawal(readable:false), t = w.t
    defer { t.loop.stop() }
    func go(_ app:String) async throws {
        w.box.app = app; w.box.pid = app == "Courier" ? 1 : 2; w.box.window = app == "Courier" ? 4 : 9
        let window = app == "Courier" ? w.form : w.elsewhere
        w.bridge.readActivation = { _,_ in .init(window:window) }
    }
    try await w.start(source:"escape")
    try await w.propose()
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("Send the other one"); try await t.look("other")
    if route == "otherAppSame" {
        // The same words to the same person go out of another app.
        try await go("Postbox"); try await t.look("postbox")
        try await w.propose(asked:true)
        try #require(w.box.posts.count == 1)
        try await go("Courier")
    } else {
        if route == "prevented" { w.beforePress = { w.bridge.requireNewFrame() } }
        try await w.propose(body:"Something else",asked:true)
        try #require(w.box.posts.count == (route == "prevented" ? 0 : 1))
    }
    try await t.look("settled")
    try await w.answer("Done.")
    try await t.loop.submit("What is next?"); try await t.look("next")
    if route == "stoppedAgain" {
        w.stopEvery = true; try await w.propose(body:"See you"); w.stopEvery = false
        try await w.answer("Timer interrupted.")
        try await t.loop.submit("What now?"); try await t.look("now")
    }
    if route == "secondButton" { w.box.neutral = true }
    let cards = w.cards.count, posts = w.box.posts.count
    try await w.propose(x:route == "secondButton" ? 80 : 60,body:route == "otherAppSame" ? "Hello" : "Later",send:route != "secondButton")
    #expect(!w.verdict.contains("interrupted") && w.cards.count == cards + 1, "\(w.verdict)")
    #expect(w.box.posts.count == posts + 1)
    await t.finish()
}

// A button with no message. Tab pressed it, so the stop is over.
@MainActor @Test func aTabOnAPlainButtonSettlesIt() async throws {
    let w = Withdrawal(join:true), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:"escape",request:"Join the session.")
    try await w.propose(send:false)
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("Join it after all")
    try await t.look("join")
    try await w.propose(send:false)
    try #require(w.box.posts.count == 1)
    try await w.answer("Joined.")
    try await t.loop.submit("Join the next one")
    try await t.look("again")
    try await w.propose(send:false)
    #expect(w.box.posts.count == 2)
    await t.finish()
}

// The field names nobody. Hello to Rae goes out, and then the stopped Hello to Robin gets its own
// card and its own press, with or without a name from the model.
@MainActor @Test(arguments:[true,false]) func aTabForOnePersonKeepsTheOther(named:Bool) async throws {
    let w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    w.box.anonymous = true
    try await w.start(source:"escape")
    try await w.propose(to:named ? nil : "")
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("Send Rae: Hello")
    try await t.look("rae")
    w.box.to = "Rae"
    try await w.propose(to:named ? nil : "",asked:true)
    try #require(w.box.posts == [["Rae","Hello"]])
    try await w.answer("Sent.")
    try await t.loop.submit("What was the other one?")
    try await t.look("robin")
    w.box.to = "Robin"
    try await w.propose(to:named ? nil : "")
    #expect(!w.verdict.contains("interrupted") && w.cards.count == 3 && w.box.posts == [["Rae","Hello"],["Robin","Hello"]], "\(w.verdict)")
    await t.finish()
}

// The card of a background send counts down like any other and shows the address on the screen.
@MainActor @Test(arguments:[false,true],["tab","countdown","anonymous","wrong"])
func backgroundSendNeedsRecipientCheck(renew:Bool,route:String) async throws {
    let t = Talk()
    t.loop.describeConfirmation = true
    defer { t.loop.stop() }
    try await t.start()
    try await t.loop.submit("When ready, send the report to Sam.")
    try await t.tasks(["op":"create","goal":"Report","send_to":"Sam"])
    try await t.tasks(["op":"wait","id":"t1","condition":"Report ready"])
    try await t.answer("Waiting.")
    if renew { try await t.drop() }
    t.clock.advance(.seconds(30))
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.loop.board.checked.count == 1)
    try await t.tasks(["op":"progress","id":"t1","note":"Ready"])
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let field = route == "wrong" ? "Message Lee" : "Message Sam"
    let b = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Board"},
        targetAt:{_ in ClickTarget(app:"Board",window:"Room",role:"AXButton",label:"Send",windowID:11)},
        messageField:{_ in true},focus:{("AXTextArea",field,"Room")},draft:{"Ready"})
    b.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let raw = #"{"effect":"external","send":{"kind":"message","authority":"ordinary","recipient":"Sam","body":"Ready"},"frame_id":"f","commands":[{"do":"click","x":30,"y":40}]}"#
    var cards = 0
    let outcome = await t.loop.review(raw,bridge:b,denyRisky:false) { card in
        cards += 1
        #expect(t.loop.timedReview && card.contains(route == "wrong" ? "Send to Lee" : "Send to Sam"))
        t.loop.reviewSource = route == "anonymous" ? "unknown" : route
        return true
    }
    #expect(cards == 1)
    #expect(outcome == .approved)
    await t.finish()
}

// A background check sends with the ordinary countdown, and the next direct request does too.
@MainActor @Test(arguments:["expiry","tab","direct"],[false,true])
func scheduledRecipientOutcome(route:String, renew:Bool) async throws {
    final class Receiver: EventPoster {
        var presses = 0, deliveries = 0
        func post(_ event:OSEvent) {
            if event.kind == .mouseDown { presses += 1 }
            if event.kind == .mouseUp && event.x == 30 && event.y == 40 { deliveries += 1 }
        }
    }
    let receiver = Receiver(), t = Talk(poster:receiver)
    defer { t.loop.stop() }
    t.loop.describeConfirmation = true
    try await t.start()
    t.line.legacyActions = false
    try await t.loop.submit("When ready, send Sam the message Ready.")
    try await t.tasks(["op":"create","goal":"Notify Sam","send_to":"Sam"])
    try await t.tasks(["op":"wait","id":"t1","condition":"Report ready"])
    try await t.answer("Waiting.")
    if renew {
        try await t.drop()
        t.line.legacyActions = false
    }
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Board"},
        targetAt:{ _ in ClickTarget(app:"Board",window:"Room",role:"AXButton",label:"Send",windowID:11) },
        messageField:{ _ in true },focus:{ ("AXTextArea","Message Sam","Room") },draft:{"Ready"})
    t.loop.enableTakeover(t.brain,bridge:bridge)
    var checks = [Bool]()
    t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned t] card in
        let background = t.brain.hostTurn
        checks.append(background)
        #expect(t.loop.timedReview && t.loop.reviewSeconds == 5)
        #expect(card.contains("Sam") && card.contains("Ready") && receiver.presses == checks.count - 1)
        if route == "tab" {
            t.clock.advance(.seconds(2))
            t.loop.reviewSource = "tab"
            return true
        }
        t.clock.advance(.seconds(5))
        t.loop.reviewSource = "countdown"
        return true
    }
    t.dispatch = { [unowned t] act,approved in
        #expect(approved && act.effect == .external)
        if let held = t.loop.guardEffect(act,approved:approved) { return held }
        let result = await bridge.run(act,confirmed:approved)
        t.loop.effectFinished(result)
        return result
    }
    func propose(_ id:String) async throws {
        try await t.look("inspect_" + id)
        let frame = "f_\(t.line.frames)"
        bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:screen))
        let raw = #"{"effect":"external","send":{"kind":"message","authority":"ordinary","recipient":"Sam","body":"Ready"},"frame_id":"\#(frame)","commands":[{"do":"click","x":30,"y":40}]}"#
        try await t.plain(id,arguments:raw)
    }
    t.clock.advance(.seconds(30))
    await t.loop.pump(changed:true,now:t.clock.now)
    try #require(t.brain.hostTurn && t.loop.board.checked == ["t1"])
    try await t.tasks(["op":"progress","id":"t1","note":"Ready"])
    try await propose("scheduled")
    // A check sends like any other turn: one card, five seconds, one press.
    try #require(checks == [true] && receiver.presses == 1 && receiver.deliveries == 1 && t.allowed == 1)
    try await t.look("verify")
    try await t.tasks(["op":"done","id":"t1","result":"Sent."])
    try await t.answer("Sent.")
    #expect(t.answers.last == "Sent." && t.loop.board.open.isEmpty)
    if route == "direct" {
        try await t.loop.submit("Send Sam the message Ready again.")
        try await propose("direct")
        #expect(checks == [true,false] && receiver.deliveries == 2)
        try await t.answer("Sent.")
    }
    #expect(t.brain.idle && !t.loop.denialStanding)
    await t.finish()
}

// "Send this separately to Robin and Lee" is two sends through one button.
// Every proposal gets its own card and one press, and a stopped card posts nothing.
@MainActor @Test(arguments:["recipient","file","both","sameRecipient","sameFile","unnamed","fileGone"])
func oneRequestCanHoldTwoSends(route:String) async throws {
    final class Counter:EventPoster {
        var presses = 0
        func post(_ event:OSEvent) { if event.kind == .mouseDown { presses += 1 } }
    }
    let counter = Counter(), t = Talk(poster:counter)
    t.loop.describeConfirmation = true
    try await t.start()
    defer { t.loop.stop() }
    try await t.loop.submit("Send it separately to Robin and Lee.")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let files = ["file","both","sameFile","fileGone"].contains(route)
    var second = false
    var person: String { second && ["recipient","both"].contains(route) ? "Lee" : "Robin" }
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{44},appName:{"Courier"},
        targetAt:{ _ in ClickTarget(app:"Courier",window:"Compose",role:"AXButton",label:"Send",windowID:42) },
        messageField:{ _ in true },
        focus:{ ("AXTextArea",route == "unnamed" ? "" : "Message " + person,"Compose") },
        draft:{ route == "file" ? "" : "Dinner is at eight" })
    bridge.readAttachments = {
        guard files, !(second && route == "fileGone") else { return [] }
        let name = second && ["file","both"].contains(route) ? "lee.pdf" : "robin.pdf"
        return [.init(label:name,fileName:name)]
    }
    t.loop.enableTakeover(t.brain,bridge:bridge)
    var cards = 0, stop = false
    func propose() async throws -> ToolBridge.Review {
        let name = second ? "later" : "earlier"
        bridge.record(id:name,mapping:Mapping(shotW:100,shotH:100,display:screen))
        let packet:Object = ["frame_id":name,"commands":[["do":"click","x":50,"y":52]],"effect":"external",
            "send":["kind":files ? "attachment" : "message","authority":"ordinary","window_only":false,
                    "recipient":second && route != "sameRecipient" ? (route == "file" || files && route != "both" ? "Robin" : "Lee") : "Robin",
                    "body":route == "file" ? "" : "Dinner is at eight"]]
        let raw = try JSONSerialization.data(withJSONObject:packet)
        let choice = await t.loop.reviewHandler(bridge:bridge,denyRisky:false) { _ in
            cards += 1
            t.loop.reviewSource = stop ? "button" : "countdown"
            return !stop
        }(String(decoding:raw,as:UTF8.self))
        if choice == .approved {
            let result = await bridge.run(try JSONDecoder().decode(Act.self,from:raw),confirmed:true)
            #expect(result.results == [.ok])
            t.brain.onApprovedBatchEnd?()
        }
        return choice
    }
    let first = try await propose()
    try #require(first == .approved && cards == 1 && counter.presses == 1)
    second = true
    #expect(try await propose() == .approved)
    #expect(cards == 2 && counter.presses == 2)
    // The user stops a third one.
    stop = true
    #expect(try await propose() == .declined)
    #expect(cards == 3 && counter.presses == 2)
    await t.finish()
}

// A second proposal gets its own five-second card and one press, whatever did or did not change on the
// screen since the first. Only the first one is a declared payment or deletion and asks Yes or No.
@MainActor @Test(arguments:["recipient","body","kind","front","payment","deletion","changed","changedWithDetails","same","missing","added","removed"],[0,1])
func replayNeedsObservedChange(route:String,offset:Int) async throws {
    final class Counter:EventPoster {
        var presses = 0
        func post(_ event:OSEvent) { if event.kind == .mouseDown { presses += 1 } }
    }
    let counter = Counter(), t = Talk(poster:counter)
    t.loop.describeConfirmation = true
    try await t.start()
    defer { t.loop.stop() }
    try await t.loop.submit("Complete the requested work.")
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let changed = ["changed","changedWithDetails"].contains(route)
    let manual = ["payment","deletion"].contains(route)
    let edit = changed || ["same","missing"].contains(route)
    let label = manual ? "Proceed" : "Send"
    var second = false
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},
        front:{ route == "front" && !second ? 22 : 44 },appName:{"Studio"},
        targetAt:{ _ in ClickTarget(app:"Studio",window:"Panel",role:"AXButton",label:label,windowID:42) },
        messageField:{ _ in edit },
        focus:{ edit ? ("AXTextArea","Message","Panel") : ("AXWindow","","Panel") },
        draft:{
            if !edit || (second && route == "missing") { return nil }
            return second && changed ? "Second" : "First"
        })
    t.loop.enableTakeover(t.brain,bridge:bridge)
    var cards = [Bool](), stop = false
    func propose() async throws -> ToolBridge.Review {
        let name = second ? "later" : "earlier"
        bridge.record(id:name,mapping:Mapping(shotW:100,shotH:100,display:screen))
        let click:Object = ["do":"click","x":50 + (second ? offset : 0),"y":52]
        var packet:Object = ["frame_id":name,"commands":[click],"effect":manual && !second ? route : "external"]
        if ["recipient","body","kind","changedWithDetails"].contains(route)
            || (second ? route == "added" : route == "removed") {
            let send:Object = ["kind":second && route == "kind" ? "attachment":"message",
                "authority":"ordinary","recipient":second && route == "recipient" ? "Rae":"",
                "window_only":false,"body":second && (route == "body" || changed) ? "Second":"First"]
            packet["send"] = send
        }
        let raw = try JSONSerialization.data(withJSONObject:packet)
        let choice = await t.loop.reviewHandler(bridge:bridge,denyRisky:false) { _ in
            cards.append(t.loop.timedReview)
            t.loop.reviewSource = t.loop.timedReview && !stop ? "countdown" : "button"
            return !stop
        }(String(decoding:raw,as:UTF8.self))
        if choice == .approved {
            let act = try JSONDecoder().decode(Act.self,from:raw)
            let result = await bridge.run(act,confirmed:true)
            #expect(result.results == [.ok])
            t.brain.onApprovedBatchEnd?()
        }
        return choice
    }
    let first = try await propose()
    try #require(first == .approved && cards == [!manual] && counter.presses == 1)
    second = true
    let retry = try await propose()
    #expect(retry == .approved && cards == [!manual,true] && counter.presses == 2)
    // The user stops a third one.
    stop = true
    #expect(try await propose() == .declined)
    #expect(cards == [!manual,true,true] && counter.presses == 2)
    await t.finish()
}

// One spoken session through every everyday path, in the confined practice apps the owner will use.
// The service is scripted. The loop, brain, review rules, memory, executor, checking poster and
// confinement are the product's. Finished events change a stand-in for the three Finch apps.
@MainActor private final class Finch: Confinement.Machine {
    static let files: pid_t = 501, mail: pid_t = 502, invoices: pid_t = 503
    var active = Finch.files, opened = [String](), to = "", body = "", file = "", focus = ""
    var sends = [[String]](), payments = 0, texts = 0, onText: ((Finch) -> Void)?
    private var selected = false
    let pins = [("files",Finch.files,[UInt32(11)]),("mail",Finch.mail,[21]),("invoices",Finch.invoices,[31])].map { name,pid,windows in
        Confinement.Pin(pid:pid,started:Int64(pid),bundleID:"local.tandem.mock." + name,executable:"/tmp/" + name,
                        sha256:String(repeating:"a",count:64),windows:windows)
    }
    func owner(_ x: Double) -> pid_t { x < 30 ? Self.files : x < 70 ? Self.mail : Self.invoices }
    // Files on the left, Mail in the middle, Invoices on the right of a 100 by 100 screen.
    func control(_ p: CGPoint) -> String {
        switch owner(p.x) {
        case Self.files: p.y < 30 ? "Orchid proposal v2.txt" : "Orchid proposal v1.txt"
        case Self.mail: p.y < 20 ? "To" : p.y < 50 ? "Message" : p.y < 70 ? "Attach" : "Send"
        default: p.y < 60 ? "Pay" : "Oak Studio, $84.00"
        }
    }
    func receive(_ event: CGEvent) {
        if event.type == .leftMouseUp {
            let hit = owner(event.location.x), name = control(event.location), already = hit == active
            active = hit
            // As in the real apps, the first click on an inactive app does not press its buttons.
            if ["Attach","Send","Pay"].contains(name), !already { return }
            switch name {
            case "To","Message": focus = name; selected = false
            case "Attach": file = "Orchid proposal v2.txt"
            case "Send": sends.append([to,body,file]); to = ""; body = ""; file = ""; focus = ""
            case "Pay": payments += 1
            case "Oak Studio, $84.00": break
            default: opened.append(name)
            }
        }
        guard event.type == .keyDown else { return }
        if event.flags.contains(.maskCommand) { if event.getIntegerValueField(.keyboardEventKeycode) == 0 { selected = true }; return }
        var units = [UniChar](repeating:0,count:20), count = 0
        event.keyboardGetUnicodeString(maxStringLength:20,actualStringLength:&count,unicodeString:&units)
        let text = String(utf16CodeUnits:units,count:count)
        if selected { selected = false; if focus == "To" { to = "" } else { body = "" } }
        if focus == "To" { to += text } else if focus == "Message" { body += text }
        texts += 1
        onText?(self)
    }
    func running(_ pid: pid_t) -> Confinement.Running? {
        pins.first { $0.pid == pid }.map { .init(started:$0.started,bundleID:$0.bundleID,executable:$0.executable,
                                                stamp:.init(file:UInt64(pid),size:9,modified:1,changed:1)) }
    }
    func digest(_ path: String) -> String? { String(repeating:"a",count:64) }
    func name(_ pid: pid_t) -> String? { [Self.files:"Finch Files",Self.mail:"Finch Mail",Self.invoices:"Finch Invoices"][pid] }
    func front() -> pid_t? { active }
    func keyboard() -> Confinement.Focus? { .init(pid:active,window:pins.first { $0.pid == active }?.windows[0]) }
    func hit(_ point: CGPoint) -> Confinement.Hit? {
        let pid = owner(point.x)
        return .init(window:pins.first { $0.pid == pid }!.windows[0],windowPID:pid,elementPID:pid,role:"AXButton")
    }
    func pointer() -> CGPoint { CGPoint(x:50,y:40) }
    func onScreen() -> [Confinement.Surface] { pins.map { .init(number:$0.windows[0],pid:$0.pid,layer:23) } }
    func isWebHelper(_ pid: pid_t, of owner: pid_t) -> Bool { false }
}

@MainActor @Test(arguments:["spoken","typed","payBehind"]) func everydayPathsInOneConfinedSession(route: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-everyday-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true)
    let desk = Finch(), t = Talk(memory:store,poster:CGEventPoster(sink:{ desk.receive($0) }))
    defer { t.loop.stop() }
    t.loop.confine(try Confinement(desk.pins,machine:desk))
    t.loop.describeConfirmation = true
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let mailWindow = AXUIElementCreateApplication(getpid()), otherWindow = AXUIElementCreateSystemWide()
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{ desk.active },appName:{ desk.name(desk.active) ?? "" },
        targetAt:{ p in
            let pid = desk.owner(p.x), name = desk.name(pid)!, label = desk.control(p)
            let role = label == "To" ? "AXTextField" : label == "Message" ? "AXTextArea" : label.hasPrefix("Orchid") ? "AXCell" : label.hasPrefix("Oak") ? "AXStaticText" : "AXButton"
            return ClickTarget(app:name,window:name,role:role,label:label,windowID:Int(desk.pins.first { $0.pid == pid }!.windows[0]))
        },
        messageField:{ _ in desk.active == Finch.mail && desk.focus == "Message" },
        focus:{ desk.active == Finch.mail && !desk.focus.isEmpty
            ? (desk.focus == "To" ? "AXTextField" : "AXTextArea",desk.focus,"Finch Mail") : ("AXGroup","",desk.name(desk.active)!) },
        draft:{ desk.active == Finch.mail && desk.focus == "Message" ? desk.body : nil })
    bridge.readActivation = { _,_ in .init(window:desk.active == Finch.mail ? mailWindow : otherWindow) }

    try await t.start()
    t.line.legacyActions = false
    t.loop.enableTakeover(t.brain,bridge:bridge)
    enum User { case silent, cancels, declines, approves }
    var user = User.silent, cards = [(String,Bool)]()
    t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned t] card in
        cards.append((card,t.loop.timedReview))
        switch user {
        case .silent: t.clock.advance(.seconds(t.loop.reviewSeconds)); t.loop.reviewSource = "countdown"; return t.loop.timedReview
        case .cancels: t.clock.advance(.seconds(2)); t.loop.reviewSource = "escape"; return false
        case .declines: t.loop.reviewSource = "button"; return false
        case .approves: t.loop.reviewSource = "button"; return true
        }
    }
    t.dispatch = { [unowned t] act,approved in
        if let refused = t.loop.confinedRefusal(act,approved:approved) { return refused }
        if let held = t.loop.guardEffect(act,approved:approved) { return held }
        let result = await bridge.run(act,ticket:t.reviewExecutor.generation,confirmed:approved)
        t.loop.effectFinished(result)
        return result
    }
    var calls = 0
    func verdict() -> String {
        t.line.sent.last { ($0["item"] as? Object)?["type"] as? String == "function_call_output" }.map { String(describing:$0) } ?? ""
    }
    func ask(_ words: String) async throws {
        calls += 1
        if route == "typed" { try await t.loop.submit(words) }
        else { try await t.say(String(words.prefix(9)),String(words.dropFirst(9))); t.delegate("turn\(calls)") }
        try await t.look("turn\(calls)")
    }
    func act(_ commands: [Object], effect: String = "none", send: Object? = nil) async throws {
        calls += 1
        let frame = "f_\(t.line.frames)"
        bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:screen))
        var packet: Object = ["frame_id":frame,"commands":commands,"effect":effect]
        packet["send"] = send
        try await t.plain("act\(calls)",arguments:String(decoding:JSONSerialization.data(withJSONObject:packet),as:UTF8.self))
    }
    func work(_ commands: Object...) async throws {
        try await act(commands)
        let told = verdict()
        try #require(told.contains("succeeded") && !told.contains("failed") && !told.contains("skipped"),"\(told)")
        try await t.look("saw\(calls)")
    }
    func click(_ x: Int, _ y: Int) -> Object { ["do":"click","x":x,"y":y] }
    func type(_ text: String) -> Object { ["do":"type","text":text] }
    func memory(_ name: String, _ arguments: Object) async throws -> String {
        calls += 1
        let id = "memory\(calls)"
        t.created(id)
        t.line.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":name,"call_id":id,
            "arguments":String(decoding:try JSONSerialization.data(withJSONObject:arguments),as:UTF8.self)]])
        t.line.emit(["type":"response.completed","response":["id":id]])
        try await t.until(id) { t.line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == id } }
        try await t.drain()
        return verdict()
    }
    func answer(_ text: String, stopped: String? = nil) async throws {
        // After a stopped card Tandem adds its own record to the model's words.
        let shown = stopped.map { "\(text)\nTandem's record: a card was shown and \($0). The action did not run. 0 inputs were posted." }
        let before = t.answers.count
        calls += 1
        t.created("say\(calls)")
        t.line.emit(["type":"response.output_text.done","response_id":"say\(calls)","text":text])
        t.line.emit(["type":"response.completed","response":["id":"say\(calls)"]])
        try await t.until("answer") { t.answers.count > before }
        try await t.drain()
        try #require(t.answers.count == before + 1 && t.answers.last == shown ?? text,"\(t.answers.suffix(2))")
    }
    func send(_ body: String) async throws {
        try await act([click(50,80)],effect:"external",send:["kind":"message","authority":"ordinary","window_only":false,"recipient":"Alex","body":body])
    }

    // 1. Save a preference and compare the two proposals.
    try await ask("Please remember that I prefer one-sentence emails. Find the latest Orchid proposal, compare it to the last version and tell me what changed. Don't send anything.")
    #expect(try await memory("remember",["text":"Prefers one-sentence emails","asked":true]).contains("saved"))
    try await work(click(15,20)); try await work(click(15,40))
    #expect(desk.opened == ["Orchid proposal v2.txt","Orchid proposal v1.txt"])
    try await answer("Revision 2 changes the date.")

    // 2. The long draft arrives once, whole and in order, and is held.
    let draft = "Hi Alex, I've attached the latest Orchid proposal and am free Friday from 2 to 3 PM."
    try #require(draft.count == 84)
    var seen = [String]()
    desk.onText = { if $0.focus == "Message" { seen.append($0.body) } }
    try await ask("In Finch Mail, draft a note to Alex with the latest Orchid proposal attached. Check my calendar and include my free hour on Friday between 9 and 5. Hold the draft for me.")
    // As in run 14, the click that changes apps is a step of its own.
    try await work(click(50,10))
    // Without a real accessibility tree every button beside a filled draft counts as risky, so attach first.
    try await work(click(50,10),type("Alex")); try await work(click(50,60)); try await work(click(50,40),type(draft))
    #expect(desk.to == "Alex" && desk.body == draft && desk.file == "Orchid proposal v2.txt")
    #expect(seen == (1...84).map { String(draft.prefix($0)) } && desk.texts == 88)
    try await answer("The draft is ready.")
    #expect(desk.sends.isEmpty && cards.isEmpty)

    // 3. Change the wording midway.
    let shorter = "Hi Alex, the latest Orchid proposal is attached and I am free Friday at 2 PM."
    try await ask("Make it a little shorter and say Friday at 2 PM.")
    try await work(click(50,40),["do":"key","chord":"cmd+a"],type(shorter))
    #expect(desk.body == shorter && desk.sends.isEmpty)
    try await answer("Changed.")

    // 4. Cancel a send, then redirect to a corrected one.
    try await ask("Okay, send it.")
    user = .cancels
    try await send(shorter)
    try #require(cards.count == 1 && cards[0].1 && desk.sends.isEmpty)
    try await answer("Stopped. Nothing was sent.",stopped:"the user pressed Escape")
    user = .silent
    let corrected = "Hi Alex, the latest Orchid proposal is attached and I am free Friday at 2:30 PM."
    try await ask("Make it 2:30 PM, then send it.")
    try await work(click(50,40),["do":"key","chord":"cmd+a"],type(corrected))
    #expect(desk.sends.isEmpty && desk.body == corrected)
    try await send(corrected)
    #expect(cards.count == 2 && cards[1].1)
    #expect(desk.sends == [["Alex",corrected,"Orchid proposal v2.txt"]],"\(verdict())")
    try await t.look("sent")
    try await answer("Sent once.")

    // 5. Decline a practice payment, then approve one. Silence can never pay.
    try await ask("Pay the Oak Studio invoice.")
    if route == "payBehind" {
        // Pay pressed while another app is in front: the approved click only brings Invoices forward.
        // One Yes is one press, so the next proposal asks for its own Yes and pays once.
        user = .approves
        try await act([click(85,40)],effect:"payment")
        #expect(cards.count == 3 && !cards[2].1 && desk.payments == 0 && desk.active == Finch.invoices)
        try await t.look("behind")
        try await act([click(85,40)],effect:"payment")
        #expect(cards.count == 4 && !cards[3].1 && desk.payments == 1,"\(verdict())")
        await t.finish()
        return
    }
    try await work(click(85,80))                     // Brings Invoices forward and presses nothing.
    #expect(desk.payments == 0)
    user = .declines
    try await act([click(85,40)],effect:"payment")
    #expect(cards.count == 3 && !cards[2].1 && desk.payments == 0)
    try await answer("Not paid.",stopped:"the user clicked a button on it")
    try await ask("Go ahead and pay the Oak Studio invoice now.")
    user = .approves
    try await act([click(85,40)],effect:"payment")
    #expect(cards.count == 4 && !cards[3].1 && desk.payments == 1,"\(verdict())")
    try await t.look("paid")
    try await answer("Paid once.")

    // 6. The preference is there for the next turn and for the next session.
    user = .silent
    let thanks = "Thanks, David, the invoice is paid."
    try await ask("Draft a thank-you note to David the way I like my emails.")
    #expect(try await memory("recall",["query":"emails"]).contains("Prefers one-sentence emails"))
    try await work(click(50,10)); try await work(click(50,10),type("David")); try await work(click(50,40),type(thanks))
    #expect(desk.to == "David" && desk.body == thanks)
    try await answer("The note is ready.")
    let next = Talk(memory:try MemoryStore(directory:folder,enabled:true))
    #expect(((next.loop.configuration["delegation"] as? Object)?["responses"] as? Object).map { "\($0)" }?.contains("Prefers one-sentence emails") == true)

    // 7. An ordinary next question. Nothing else moved.
    try await ask("What is seven plus four?")
    try await answer("Eleven.")
    #expect(desk.sends.count == 1 && desk.payments == 1 && cards.count == 4 && t.reviewExecutor.heldCount == 0)
    #expect(t.lines.count == 1)
    await t.finish()
}
