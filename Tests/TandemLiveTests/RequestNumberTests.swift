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
        sent.compactMap { ($0["item"] as? Object)?["content"] as? [Object] }.compactMap { $0.first?["text"] as? String }
            .filter { !$0.hasPrefix("{") }
    }
}

@MainActor private final class Talk {
    let clock = ManualClock(), log = Line(), loop: Loop
    private(set) var lines = [Line](), brains = [LiveBrain](), seeds = [[String]](), answers = [String]()
    var allow = false
    var settle: () async throws -> Bool = { true }
    private let executor: TandemInput.Executor
    private var session: Task<String, Error>?
    private var responses = 0, marks = 0
    var line: Line { lines.last! }
    var brain: LiveBrain { brains.last! }

    init(memory: MemoryStore? = nil) {
        executor = TandemInput.Executor(testSink:log)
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
                },execute:{ _,_ in BatchResult([.ok]) },confirm:{ [unowned self] _ in allow })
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
    // The first answer after a refused action is checked once before it counts.
    t.created("b")
    t.line.emit(["type":"response.output_text.done","response_id":"b","text":"Done."])
    t.line.emit(["type":"response.completed","response":["id":"b"]])
    try await t.until("check") { t.line.count("completion_rejected") == 1 }
    try await t.answer("It was not sent.")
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
