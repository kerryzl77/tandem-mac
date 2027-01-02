import ApplicationServices
import ClockSupport
import CoreGraphics
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// Paths that the bounded models found. The product's loop, brain, ledger and
// review run over a scripted service. Nothing reaches the desktop.

@MainActor private final class Wire: Brain, SessionLog, EventPoster {
    let (events, stream) = AsyncStream<Data>.makeStream()
    var sent = [Object](), rows = [Object](), frames = 0, executed = [Act]()
    func connect(key: String) async throws {}
    func send(_ event: Object) throws { sent.append(event) }
    func close() { stream.finish() }
    func write(_ direction: String, _ event: Object) { rows.append(event) }
    func safe(_ text: String) -> String { text }
    var presses = 0
    func post(_ event: OSEvent) throws { if event.kind == .keyDown || event.kind == .mouseDown { presses += 1 } }
    func emit(_ event: Object) { stream.yield(try! JSONSerialization.data(withJSONObject:event)) }
    func count(_ type: String) -> Int { rows.filter { $0["type"] as? String == type }.count }
    func reasons(_ type: String) -> [String] { rows.filter { $0["type"] as? String == type }.map { $0["reason"] as? String ?? "" } }
    var creates: Int { sent.filter { $0["type"] as? String == "response.create" }.count }
    func output(_ call: String) -> String? {
        let item = sent.compactMap { $0["item"] as? Object }.last { $0["call_id"] as? String == call }
        return (item?["output"] as? [Object])?.first?["text"] as? String
    }
}

@MainActor private final class Rig {
    let clock = ManualClock(), log = Wire(), executor: TandemInput.Executor, loop: Loop
    private(set) var wires = [Wire](), brains = [LiveBrain](), seeds = [[String]](), answers = [String]()
    var decide: ((String) async -> ToolBridge.Review)?
    var result: (Act) -> BatchResult = { BatchResult(Array(repeating:.ok,count:$0.commands.count)) }
    // One readable draft to Robin.
    private(set) var bridge: ToolBridge!
    var source = "countdown", choice = true
    var message = "See you at lunch"
    var posts = true                 // An approved batch reaches the screen.
    var hangs = false                // The next batch never reports a result.
    private var session: Task<String, Error>?, marks = 0, calls = 0
    var wire: Wire { wires.last! }
    var brain: LiveBrain { brains.last! }
    var newest: String { "f_\(wires.count)_\(wire.frames)" }
    // The display every bridge in these tests uses.
    let map = Mapping(shotW:100,shotH:100,display:DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1))

    init() {
        executor = TandemInput.Executor(testSink:log)
        loop = Loop(executor:executor,log:log)
        loop.clock = clock
        loop.tasksEnabled = true
        loop.describeConfirmation = true
        bridge = ToolBridge(executor:executor,layout:{ [map] in [map.display] },front:{ 1 },appName:{ "Chat" },
            messageField:{ _ in true },focus:{ ("AXTextField","Message Robin","Robin") },draft:{ [unowned self] in message })
        decide = { [unowned self] raw in
            bridge.record(id:(try? JSONDecoder().decode(Act.self,from:Data(raw.utf8)))?.frame_id ?? "",mapping:map)
            return await loop.review(raw,bridge:bridge,denyRisky:false) { [unowned self] card in
                cards.append(card)
                loop.reviewSource = source
                return choice
            }
        }
        loop.onAnswer = { [unowned self] in answers.append($0) }
    }
    // Wired as Loop.attempt wires it, with the ledger around every batch.
    func start() async throws {
        session = Task { [unowned self] in
            try await loop.sustain(renew:true) { [unowned self] seed in
                let wire = Wire(), peer = wires.count + 1
                let live = LiveBrain(transport:wire,log:wire,settle:{ true },capture:{
                    wire.frames += 1
                    return (Frame(id:"f_\(peer)_\(wire.frames)",bounds:CGRect(x:0,y:0,width:100,height:100),width:100,height:100),Data([0]),wire.frames)
                },execute:{ [unowned self] act,approved in
                    if let held = loop.guardEffect(act,approved:approved) { return held }
                    wire.executed.append(act)
                    if hangs { hangs = false; try await Task.sleep(for:.seconds(600)) }
                    if approved, posts, let command = act.commands[0] {
                        try await executor.execute(command,mapping:map,ticket:executor.generation)
                    }
                    let value = result(act)
                    loop.effectFinished(value)
                    return value
                },review:{ [unowned self] in await decide?($0) ?? .declined })
                live.clock = clock
                loop.attachTasks(live)
                loop.attachRequests(live)
                live.seed = seed ?? []
                seeds.append(seed ?? [])
                wires.append(wire)
                brains.append(live)
                defer { live.close() }
                if seed != nil { loop.restore(live) }
                return try await live.run { [unowned self] in
                    loop.enableTakeover(live,bridge:bridge)
                    if seed != nil { loop.reconnected() }
                }
            }
        }
        try await opened(1)
    }
    func opened(_ count: Int) async throws {
        try await until("connection \(count)") { wires.count == count }
        wire.emit(["type":"session.started"])
        try await until("first frame") { wire.frames >= 1 && !loop.reconnecting }
        try await drain()
    }
    // `dead` cancels a batch that is still running, as the session's own tick does for a lost link.
    func drop(dead: Bool = false) async throws {
        let count = wires.count, ends = log.count("connection_ended")
        if dead { loop.transport(.down,now:clock.now) } else { wire.close() }
        try await until("gap") { log.count("connection_ended") == ends + 1 }
        clock.advance(.seconds(40))
        try await opened(count + 1)
    }
    func finish() async { loop.stop(); wire.close(); _ = try? await session?.value }
    func until(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<20_000 { if done() { return }; await Task.yield() }
        throw Failure("Never happened: " + what)
    }
    func drain() async throws {
        marks += 1
        let mark = "test.mark\(marks)", wire = wire
        wire.emit(["type":mark])
        try await until(mark) { wire.count(mark) == 1 }
        for _ in 0..<200 { await Task.yield() }
    }
    func say(_ words: String) async throws {
        wire.emit(["type":"session.input_transcript.delta","delta":words])
        try await drain()
    }
    func delegate() async throws -> String {
        calls += 1
        wire.emit(["type":"session.delegation.created","delegation":["response_id":"d\(calls)"]])
        try await drain()
        return "d\(calls)"
    }
    // One act in a response of its own, or in a delegated one. Returns what the model was told.
    @discardableResult func act(_ command: String, extra: String = #","effect":"none""#, in response: String? = nil, frame: String? = nil, waits: Bool = true) async throws -> String {
        calls += 1
        let id = response ?? "r\(calls)", call = "c\(calls)", wire = wire
        wire.emit(["type":"response.created","response":["id":id]])
        wire.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":"act",
            "arguments":#"{"frame_id":"\#(frame ?? newest)","commands":[\#(command)]\#(extra)}"#,"call_id":call]])
        wire.emit(["type":"response.completed","response":["id":id]])
        try await until("result of " + call) { wire.output(call) != nil }
        if waits { try await drain() }
        return wire.output(call) ?? ""
    }
    func look() async throws {
        calls += 1
        let id = "r\(calls)", call = "c\(calls)", wire = wire
        wire.emit(["type":"response.created","response":["id":id]])
        wire.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":"look","arguments":"{}","call_id":call]])
        wire.emit(["type":"response.completed","response":["id":id]])
        try await until("result of " + call) { wire.output(call) != nil }
        try await drain()
    }
    func answer(_ text: String = "Done", in response: String? = nil) async throws {
        calls += 1
        let id = response ?? "r\(calls)", count = answers.count
        wire.emit(["type":"response.created","response":["id":id]])
        wire.emit(["type":"response.output_text.done","response_id":id,"text":text])
        wire.emit(["type":"response.completed","response":["id":id]])
        try await until("answer") { answers.count == count + 1 }
        try await drain()
    }
    // The model ends its turn. True if the app took the answer, false if it asked for a check.
    func reply(_ text: String) async throws -> Bool {
        calls += 1
        let id = "r\(calls)", count = answers.count, checks = wire.count("completion_rejected")
        wire.emit(["type":"response.created","response":["id":id]])
        wire.emit(["type":"response.output_text.done","response_id":id,"text":text])
        wire.emit(["type":"response.completed","response":["id":id]])
        try await until("answer or check") { answers.count > count || wire.count("completion_rejected") > checks }
        try await drain()
        return answers.count > count
    }
    func fill(to count: Int) throws {
        for _ in brain.history.items..<count {
            try brain.send(["type":"response.item.create","item":["type":"message","role":"user",
                            "content":[["type":"input_text","text":"Earlier progress"]]] as Object])
        }
    }
    // The product's own review of a send in a readable editor. `cards` records what was shown.
    var cards = [String](), draft = "Ready at 3."
    func send(_ kind: String = "assistant") async -> ToolBridge.Review {
        let bridge = ToolBridge(executor:executor,layout:{ [map] in [map.display] },front:{ 1 })
        bridge.assistantComposer = { [unowned self] _ in .init(destination:"Rowan",text:draft,assistant:true) }
        bridge.record(id:"draft",mapping:map)
        return await loop.review(#"{"frame_id":"draft","effect":"external","commands":[{"do":"key","chord":"return"}],"send":{"authority":"ordinary","kind":"\#(kind)","recipient":"Rowan"}}"#,
                                 bridge:bridge,denyRisky:false) { [unowned self] card in
            cards.append(card)
            loop.reviewSource = "countdown"
            return true
        }
    }
}



private let press = #"{"do":"key","chord":"return"}"#
private func message(_ kind: String, _ body: String, _ effect: String) -> String {
    #","effect":"\#(effect)","send":{"authority":"ordinary","kind":"\#(kind)","recipient":"Robin","body":"\#(body)"}"#
}

// The user presses Escape on two cards for lunch, and "make it dinner" trails into the same request. The
// correction runs without the user saying it twice, and dinner goes out once after its own card.
@MainActor @Test func aTrailingCorrectionAnswersAStandingQuestion() async throws {
    let t = Rig()
    try await t.start()
    (t.source,t.choice) = ("escape",false)
    let lunch = message("message","See you at lunch","external"), dinner = message("edit","See you at dinner","none")
    try await t.say("Tell Robin see you at lunch")
    try await t.act(press,extra:lunch,in:try await t.delegate())
    try #require(t.cards.count == 1)
    try await t.say(" Wait")
    try await t.answer("Cancelled")
    try await t.act(press,extra:lunch,in:try await t.delegate())
    try #require(t.cards.count == 2 && t.log.presses == 0)
    let ran = t.wire.executed.count
    try await t.say(" make it dinner")
    let told = try await t.act(#"{"do":"type","text":"See you at dinner"}"#,extra:dinner)
    #expect(told.contains("succeeded") && t.wire.executed.count == ran + 1)
    (t.source,t.choice,t.message) = ("countdown",true,"See you at dinner")
    try await t.act(press,extra:message("message","See you at dinner","external"))
    #expect(t.cards.count == 3 && t.log.presses == 1)
    #expect(t.cards.last?.contains("See you at dinner") == true && t.cards.last?.contains("You stopped this earlier") == false)
    await t.finish()
}
