import ClockSupport
import CoreGraphics
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// Offline, isolated. Exercise public wire event decoding and the same guard used by Loop.
// All writes go to one synthetic text field. A disconnect here drops all queued results.
// Assertions are acceptance conditions: a failure is a gap in the tested build.
@MainActor private final class ScriptChannel: Brain, SessionLog, EventPoster {
    // Historical packet replay.
    var legacyActions = true
    let (events, continuation) = AsyncStream<Data>.makeStream()
    var frameID = ""
    var outputCount = 0, creates = 0, lastOutput = ""
    func connect(key: String) async throws {}
    func send(_ event: Object) throws {
        if event["type"] as? String == "response.create" { creates += 1 }
        if let item = event["item"] as? Object, item["type"] as? String == "function_call_output" {
            outputCount += 1
            lastOutput = String(describing:item["output"] ?? "")
        }
    }
    func close() { continuation.finish() }
    func write(_ direction: String, _ event: Object) {}
    func safe(_ text: String) -> String { text }
    func post(_ event: OSEvent) throws { Issue.record("Real events forbidden") }
    func receive(_ message: Object) throws { continuation.yield(try JSONSerialization.data(withJSONObject: message)) }
}

@MainActor private final class TextFieldRun {
    let clock = ManualClock(), log = ScriptChannel()
    let loop: Loop, executor: TandemInput.Executor
    private var connections = [ScriptChannel]()
    var seed = ""
    var field = "", submissions = 0, holds = 0
    private var seq = 0, action = 0
    private var task: Task<String, Error>?
    init() {
        executor = TandemInput.Executor(testSink:log)
        loop = Loop(executor:executor, log:log)
        loop.clock = clock
        loop.tasksEnabled = true
        loop.onAnswer = { _ in }
    }
    func stop() { loop.stop(control:.button); task?.cancel() }
    func awaitState(_ whereAt:String, _ ready: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(4)
        while !ready(), ContinuousClock.now < limit { await Task.yield() }
        try #require(ready(), "Timed out during \(whereAt)")
        for _ in 0..<60 { await Task.yield() }
    }
    func start() async throws {
        task = Task { [self] in
            try await loop.sustain(renew:true) { [self] messages in
                let channel = ScriptChannel()
                seed = messages?.joined(separator:"\n") ?? ""
                connections.append(channel)
                let model = LiveBrain(transport:channel, log:channel, capture:{ [self] in
                    seq += 1
                    channel.frameID = FrameRecord.name(seq)
                    let shot = Frame(id:channel.frameID,bounds:CGRect(x:0,y:0,width:120,height:80),width:120,height:80)
                    return (shot,Data([0]),seq)
                }, execute:{ [self] act, approved in
                    if let blocked = loop.guardEffect(act, approved:approved) { holds += 1; return blocked }
                    submissions += 1
                    for step in act.commands {
                        switch step {
                        case .type(let value): field += value
                        case .wait: break
                        default: Issue.record("Unexpected command")
                        }
                    }
                    let result = BatchResult(Array(repeating:.ok,count:act.commands.count))
                    loop.effectFinished(result)
                    return result
                }, confirm:{ _ in false })
                model.clock = clock
                model.onAnswer = { _ in }
                loop.attachTasks(model)
                model.seed = messages ?? []
                if messages != nil { loop.restore(model) }
                return try await model.run { [self] in
                    loop.enableTakeover(model,bridge:ToolBridge(executor:executor))
                    if messages == nil { loop.policy.connected(expiresAt:clock.now + .seconds(300)) }
                    else { loop.reconnected() }
                }
            }
        }
        try await awaitState("initial channel") { self.connections.count == 1 }
        try connections[0].receive(["type":"session.started"])
        for _ in 0..<200 { await Task.yield() }
        try await loop.submit("Copy the text sample once. Continue with the next word when asked.")
        try await awaitState("initial frame") { !self.connections[0].frameID.isEmpty }
    }
    func disconnect() async throws {
        let before = connections.count
        let old = try #require(connections.last)
        old.close()
        try await awaitState("reconnect scheduled") { self.clock.waiting(in:.seconds(1)) || self.clock.waiting(in:.seconds(2)) }
        clock.advance(.seconds(clock.waiting(in:.seconds(1)) ? 1 : 2))
        try await awaitState("new channel") { self.connections.count == before+1 }
        let channel = try #require(connections.last)
        try channel.receive(["type":"session.started"])
        try await awaitState("new channel frame") { !channel.frameID.isEmpty }
        #expect(channel.frameID != old.frameID)
    }
    // nil means a wait. Each array is exactly one model action, regardless of command count.
    // Late: it belongs to a response that a newer typed request has replaced. It is answered and does not run.
    func act(_ chunks:[String?], late:Bool = false) async throws {
        let channel = try #require(connections.last)
        let previous = channel.outputCount, image = channel.frameID
        let commands:[Object] = chunks.map { s in if let s { return ["do":"type","text":s] }; return ["do":"wait","ms":100] }
        let payload:Object = ["commands":commands,"frame_id":image]
        let args = String(decoding:try JSONSerialization.data(withJSONObject:payload),as:UTF8.self)
        action += 1
        try channel.receive(["type":"response.created","response":["id":"R\(action)"]])
        try channel.receive(["type":"response.output_item.done","item":["type":"function_call","name":"act","call_id":"A\(action)","arguments":args]])
        try channel.receive(["type":"response.completed"])
        try await awaitState("queued action output") { channel.outputCount > previous }
        #expect((image == channel.frameID) == late)
    }
    var creates: Int { connections.last?.creates ?? 0 }
    var lastOutput: String { connections.last?.lastOutput ?? "" }
    func say(_ words:String) async throws {
        action += 1
        for event in [["type":"response.created","response":["id":"R\(action)"]],["type":"response.output_text.done","response_id":"R\(action)","text":words],
                      ["type":"response.completed","response":["id":"R\(action)"]]] as [Object] { try connections.last?.receive(event) }
        for _ in 0..<250 { await Task.yield() }
    }
    func loseHello(_ chunks:[String?] = ["hello"]) async throws {
        try await start()
        try await act(chunks)
        try #require(field == "hello" && submissions == 1)
        try await disconnect()
        #expect(chunks.compactMap { $0 }.allSatisfy { seed.contains($0) }, "Seed should describe attempted input")
    }
    func report(_ label:String) {
        print("CASE \(label) peers=\(connections.count) dispatches=\(submissions) holds=\(holds) field=[\(field)] seedHasSample=\(seed.contains("hello") || (seed.contains("he") && seed.contains("llo")))")
    }
}

@Suite(.serialized) @MainActor struct ExtraDeliveryAcceptance {
    @Test func secondLossBeforeHoldReachesModel() async throws {
        let d = TextFieldRun()
        defer { d.stop() }
        try await d.loseHello()
        try await d.act(["hello"])
        try #require(d.holds == 0 && d.field == "hellohello")
        try await d.disconnect()
        #expect(d.seed.contains("hello"), "Lost description of uncertain action on second reconnect")
        try await d.act(["hello"])
        d.report("secondDrop")
        #expect(d.field == "hellohellohello" && d.submissions == 3 && d.holds == 0)
    }

    // The connection note tells the model what ran. A repeat is its decision and runs once per call.
    @Test(arguments:["identity","split","suffixWait","prefixWait","middleWait","reverseSplit","reverseWait"])
    func equivalentWorkIsHeld(shape:String) async throws {
        let d = TextFieldRun()
        defer { d.stop() }
        var first:[String?] = ["hello"], retry:[String?] = ["hello"]
        switch shape {
        case "split": retry = ["hel","lo"]
        case "suffixWait": retry = ["hello",nil]
        case "prefixWait": retry = [nil,"hello"]
        case "middleWait": retry = ["hel",nil,"lo"]
        case "reverseSplit": first = ["he","llo"]
        case "reverseWait": first = [nil,"hello"]
        default: break
        }
        try await d.loseHello(first)
        try await d.act(retry)
        d.report(shape)
        #expect(d.field == "hellohello" && d.submissions == 2 && d.holds == 0)
    }

    @Test(arguments:["different","splitDifferent","sharedPrefix","sharedSuffix","caseChanged"])
    func newWorkStillRuns(shape:String) async throws {
        let d = TextFieldRun()
        defer { d.stop() }
        try await d.loseHello()
        let next:[String?]
        switch shape {
        case "splitDifferent": next = ["w",nil,"orld"]
        case "sharedPrefix": next = ["hel","p"]
        case "sharedSuffix": next = ["cello"]
        case "caseChanged": next = ["HELLO"]
        default: next = ["world"]
        }
        let target = "hello" + next.compactMap { $0 }.joined()
        try await d.act(next)
        d.report(shape)
        #expect(d.field == target && d.submissions == 2 && d.holds == 0)
    }
}

// The same literal is asked for again, in a second blank field. After the loss the app has asked about the open
// request by itself, and the service answers that question first. An action of that older answer was proposed
// before the typed words: it does not run, and its result says so. The answer to the typed request runs at once.
extension ExtraDeliveryAcceptance {
    @Test(arguments:["olderAnswerActs","olderAnswerSpeaks","questionAnsweredBefore"])
    func sameTextInNewRequestedField(older:String) async throws {
        let d = TextFieldRun()
        defer { d.stop() }
        try await d.loseHello()
        try await d.awaitState("question after the loss") { d.creates == 1 }
        if older == "questionAnsweredBefore" {
            // Text alone after the loss brings the one reminder of SPEC 4.2.3. Its answer closes the request.
            try await d.say("The word is in the field.")
            try await d.awaitState("one reminder") { d.creates == 2 }
            try await d.say("The word is in the field.")
            #expect(d.creates == 2)
        }
        let firstField = d.field, asked = d.creates
        d.field = ""
        let accepted = try await d.loop.submit("Now type hello once in the second blank field.")
        try #require(accepted)
        try await d.awaitState("typed request") { d.creates == asked + 1 }
        if older == "olderAnswerActs" {
            try await d.act(["hello"],late:true)
            #expect(d.submissions == 1 && d.field.isEmpty && d.lastOutput.contains("interrupted"))
        }
        if older == "olderAnswerSpeaks" { try await d.say("The word is in the field.") }
        try await d.act(["hello"])
        d.report("sameTextSecondField " + older)
        #expect(firstField == "hello" && d.field == "hello" && d.submissions == 2 && d.holds == 0)
    }
}
