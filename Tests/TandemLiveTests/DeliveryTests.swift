import ClockSupport
import CoreGraphics
import Foundation
import LiveKitWebRTC
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// When may an action's result count as known to the model? Sending only queues it on this
// Mac. These tests run the product's own reconnect loop, brain and ledger over a scripted
// peer that accepts every send, as the data channel does, and may never pass it on.

@MainActor private final class Wire: Brain, SessionLog, EventPoster {
    let (events, stream) = AsyncStream<Data>.makeStream()
    var sent = [Object](), rows = [Object]()
    var frame = ""
    func connect(key: String) async throws {}
    func send(_ event: Object) throws { sent.append(event) }
    func close() { stream.finish() }
    func write(_ direction: String, _ event: Object) { rows.append(event) }
    func safe(_ text: String) -> String { text }
    func post(_ event: OSEvent) throws { Issue.record("Unexpected desktop input") }
}

@MainActor private final class ResultDesk {
    let clock = ManualClock(), log = Wire(), loop: Loop
    private let executor: TandemInput.Executor
    private(set) var wires = [Wire](), seeds = [[String]?](), ran = [Act](), held = 0
    private var frames = 0, calls = 0
    var early = [Object]()                        // The service sends these before the next result exists.
    private var session: Task<String, Error>?
    var wire: Wire { wires.last! }

    init() {
        executor = TandemInput.Executor(testSink:log)
        loop = Loop(executor:executor,log:log)
        loop.clock = clock
        loop.tasksEnabled = true
        loop.onAnswer = { _ in }
    }

    func start(allow: Bool = false) async throws {
        session = Task { [unowned self] in
            try await loop.sustain(renew:true) { [unowned self] seed in
                let wire = Wire()
                seeds.append(seed)
                wires.append(wire)
                let brain = LiveBrain(transport:wire,log:wire,capture:{ [unowned self] in
                    frames += 1
                    wire.frame = FrameRecord.name(frames)
                    early.forEach(emit)
                    early = []
                    return (Frame(id:wire.frame,bounds:CGRect(x:0,y:0,width:100,height:100),width:100,height:100),Data([0]),frames)
                },execute:{ [unowned self] act,approved in
                    if let refused = loop.guardEffect(act,approved:approved) { held += 1; return refused }
                    ran.append(act)
                    let result = BatchResult(Array(repeating:.ok,count:act.commands.count))
                    loop.effectFinished(result)
                    return result
                },confirm:{ _ in allow })
                brain.clock = clock
                brain.onAnswer = { _ in }
                loop.attachTasks(brain)
                brain.seed = seed ?? []
                if seed != nil { loop.restore(brain) }
                return try await brain.run { [unowned self] in
                    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
                    if seed == nil { loop.policy.connected(expiresAt:clock.now + .seconds(300)) } else { loop.reconnected() }
                }
            }
        }
        await until { self.wires.count == 1 }
        emit(["type":"session.started"])
        await settle()
        try await loop.submit("Work on the sample page")
        await settle()
    }
    func stop() { loop.stop(control:.button); session?.cancel() }
    func until(_ done: () -> Bool) async { for _ in 0..<5000 where !done() { await Task.yield() } }
    func settle() async { for _ in 0..<400 { await Task.yield() } }
    func emit(_ object: Object) { wire.stream.yield(try! JSONSerialization.data(withJSONObject:object)) }
    func created(_ id: String) async { emit(["type":"response.created","response":["id":id]]); await settle() }

    // One response holding one act on the newest screenshot.
    func act(_ commands: Object..., response: Bool = true, risky: Bool = false, frame: String? = nil) async {
        calls += 1
        if response { emit(["type":"response.created","response":["id":"r\(calls)"]]) }
        var fields: Object = ["frame_id":frame ?? wire.frame,"commands":commands]
        if risky { fields["needs_confirmation"] = true }
        let text = String(decoding:try! JSONSerialization.data(withJSONObject:fields),as:UTF8.self)
        emit(["type":"response.output_item.done","item":["type":"function_call","call_id":"c\(calls)","name":"act","arguments":text]])
        emit(["type":"response.completed"])
        await settle()
    }
    func look() async {
        calls += 1
        emit(["type":"response.created","response":["id":"r\(calls)"]])
        emit(["type":"response.output_item.done","item":["type":"function_call","call_id":"c\(calls)","name":"look","arguments":"{}"]])
        emit(["type":"response.completed"])
        await settle()
    }
    func answer(_ text: String) async {
        calls += 1
        await created("answer\(calls)")
        emit(["type":"response.output_text.done","text":text])
        emit(["type":"response.completed"])
        await settle()
    }
    var resultWasQueued: Bool {
        let last = wire.sent.lastIndex { ($0["item"] as? Object)?["type"] as? String == "function_call_output" }
        return last != nil && wire.sent[last!...].contains { $0["type"] as? String == "response.create" }
    }
    // The peer closes and the next connection starts.
    func drop() async {
        wire.close()
        let next = wires.count + 1
        await until { self.clock.waiting(in:.seconds(next - 1)) }
        clock.advance(.seconds(next - 1))
        await until { self.wires.count == next }
        emit(["type":"session.started"])
        await settle()
    }
    // The model finishes its turn. The user's next instruction is ordinary work and runs at once.
    func nextInstructionWorks() async throws {
        await answer("Done.")
        // Straight after a refusal the app asks once whether the work is really done.
        if wire.rows.contains(where:{ $0["type"] as? String == "completion_rejected" }) { await answer("Yes, it is there.") }
        let before = (ran.count,held)
        try await loop.submit("Now type world")
        await settle()
        await act(["do":"type","text":"world"])
        #expect(ran.count == before.0 + 1 && held == before.1)
        #expect(ran.last?.commands == [.type("world")])
    }
    var seed: String { (seeds.last ?? nil)?.joined(separator:"\n") ?? "" }
}

@MainActor private let hello: Object = ["do":"type","text":"hello"]
private let warning = "you may not have received the result"

// The disputed case. The result and the next request were both accepted locally, then the
// peer closed and nothing showed that either arrived.
@MainActor @Test func aQueuedResultIsNotKnownToTheModel() async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start()
    await d.act(hello)
    #expect(d.ran.count == 1 && d.resultWasQueued)
    await d.drop()
    #expect(d.seed.contains(warning) && d.seed.contains("typed 5 characters"))
    let looks = d.wire.frame
    await d.act(hello)
    #expect(d.ran.count == 1 && d.held == 1)      // Held once.
    #expect(d.wire.frame != looks)                // The refusal came with a new screenshot.
    await d.act(hello)
    #expect(d.ran.count == 2 && d.held == 1)      // Never impossible.
}

// The same loss after an approved action. It is held, and then needs a new Yes as well.
@MainActor @Test func aQueuedApprovedResultIsHeldAndNeedsANewYes() async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start(allow:true)
    await d.act(hello,risky:true)
    #expect(d.ran.count == 1)
    await d.drop()
    #expect(d.seed.contains("It needed approval, which is now void"))
    await d.act(hello,risky:true)
    #expect(d.ran.count == 1 && d.held == 1)
    await d.look()                                // The existing rule after any approved action.
    await d.act(hello,risky:true)
    #expect(d.ran.count == 2 && d.held == 1)
    #expect(d.wire.rows.filter { $0["type"] as? String == "needs_confirmation" }.count == 2)
}

// The service completed a reply to the request that followed the result. It has the result.
@MainActor @Test func anAnsweredResultIsKnownAndNotHeld() async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start()
    await d.act(hello)
    await d.created("after-result")
    d.emit(["type":"response.completed"])
    await d.settle()
    await d.drop()
    #expect(!d.seed.contains(warning))
    await d.act(hello)
    #expect(d.ran.count == 2 && d.held == 0)
}

// Only the last action lacks proof. The one before it was followed by another call.
@MainActor @Test func onlyTheUnansweredActionIsUncertain() async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start()
    await d.act(["do":"type","text":"first"])
    await d.act(["do":"type","text":"second one"])
    await d.drop()
    #expect(d.seed.contains("typed 10 characters") && !d.seed.contains("typed 5 characters"))
    await d.act(["do":"type","text":"first"])
    #expect(d.held == 0 && d.ran.count == 3)
}

// Pressing the same key or Next twice is ordinary work on a live connection.
@MainActor @Test func repeatedActionsOnOneConnectionAreNeverHeld() async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start()
    for command in [["do":"key","chord":"down"], ["do":"click","x":10,"y":10]] as [Object] {
        await d.act(command)
        await d.act(command)
    }
    #expect(d.ran.count == 4 && d.held == 0)
}

// A planned swap after the answer. The finished action has proof, so nothing is uncertain.
@MainActor @Test func aQuietRenewalAfterTheAnswerLeavesNothingUncertain() async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start()
    await d.act(hello)
    await d.answer("Typed it.")
    d.loop.considerRenewal()
    await d.until { d.wires.count == 2 }
    #expect(d.log.rows.contains { $0["type"] as? String == "renewal" && $0["forced"] as? Bool == false })
    d.emit(["type":"session.started"])
    await d.settle()
    #expect(!d.seed.isEmpty && !d.seed.contains(warning))
    await d.act(hello)
    #expect(d.ran.count == 2 && d.held == 0)
}

// Two requests are out after a silence retry, so a late response may belong to the one sent
// before the result. It proves nothing, and neither does an action it holds that names an older
// screenshot or guesses the next one. Citing the screenshot from the result does.
@MainActor @Test(arguments:["none","old","number","ending","cited"])
func aLateAnswerToAnEarlierRequestProvesNothing(names: String) async throws {
    let cited = names == "cited"
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start()
    await d.act(["do":"key","chord":"down"])
    d.clock.advance(.seconds(20))                 // No answer came. The request is repeated.
    await d.settle()
    #expect(d.wire.rows.contains { $0["type"] as? String == "silence_retry" })
    let old = d.wire.frame, ending = old.suffix(6)
    await d.act(hello)                            // Its response answers one of the two.
    await d.created("late")                       // The other answer, sent before the result arrived.
    let number = d.wire.frame.dropLast(6)         // "f_4" of "f_4_k7q2m".
    let frame = ["old":old,"number":String(number),"ending":String(number + ending),"cited":d.wire.frame][names]
    if let frame { await d.act(["do":"key","chord":"up"],response:false,frame:frame) }
    await d.drop()
    #expect(d.seed.contains("typed 5 characters") == !cited)
    await d.act(hello)
    #expect(d.held == (cited ? 0 : 1))
}

// The user spoke before the action ran, and the service delegates those words afterwards.
// That response answers the speech. It does not show that the result arrived.
@MainActor @Test func aSpokenDelegationProvesNothing() async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start()
    await d.created("working")
    d.emit(["type":"session.input_transcript.delta","delta":"and make it blue"])
    await d.settle()
    await d.act(hello,response:false)
    #expect(d.ran.count == 1)
    d.emit(["type":"session.delegation.created","delegation":["response_id":"spoken"]])
    await d.created("spoken")
    await d.drop()
    #expect(d.seed.contains("typed 5 characters"))
}

@Test func aScreenshotNameCannotBeGuessed() {
    let names = Set((0..<200).map { _ in FrameRecord.name(7) })
    #expect(names.count > 190 && names.allSatisfy { $0.hasPrefix("f_7_") && $0.count == 9 })
}

// "It has everything sent before this" holds only on an ordered channel. Session opens its
// channel with the default options. (Reading the unset retry limits aborts in this library.)
@Test func theDataChannelIsOrderedByDefault() {
    #expect(LKRTCDataChannelConfiguration().isOrdered)
}

// The user may be speaking at any time, and the service answers speech without being asked. Its
// response, sent before the result, then looks like the answer to the request after the result,
// even when it completes.
@MainActor @Test(arguments:["words, response","words, response, delegation","words, delegation, response",
                            "unnamed delegation, response","response, delegation","response, words",
                            "marker, response","response, marker","unasked response, response"],[false,true])
func aResponseThatSpeechMayHaveStartedProvesNothing(order: String, completes: Bool) async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start()
    let words: Object = ["type":"session.input_transcript.delta","delta":"and make it blue"]
    let response: Object = ["type":"response.created","response":["id":"other"]]
    await d.created("working")
    if order.hasPrefix("words") { d.emit(words); await d.settle() }
    for step in order.split(separator:", ") {
        switch step {
        case "unasked response": await d.created("unasked")
        case "response": d.early.append(response)
        case "marker": d.early.append(["type":"session.speech_started","event_id":"marker"])
        case "delegation": d.early.append(["type":"session.delegation.created","delegation":["response_id":"other"]])
        case "unnamed delegation": d.early.append(["type":"session.delegation.created","delegation":["target":"responses"]])
        default: if !order.hasPrefix("words") { d.early.append(words) }
        }
    }
    await d.act(hello,response:false)
    #expect(d.ran.count == 1 && d.resultWasQueued && d.early.isEmpty)
    if completes { d.emit(["type":"response.completed","response":["id":"other"]]); await d.settle() }
    await d.drop()
    #expect(d.seed.contains(warning) && d.seed.contains("typed 5 characters"))
    await d.act(hello)
    #expect(d.ran.count == 1 && d.held == 1)
    try await d.nextInstructionWorks()
}

// Nothing was said, but a reply that did not complete may be anyone's.
@MainActor @Test(arguments:["started","response.failed","response.incomplete","response.cancelled","replaced"])
func aReplyThatDidNotCompleteProvesNothing(end: String) async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start()
    await d.drop()                                // A failed response ends a first connection for good.
    try await d.loop.submit("Go on")
    await d.settle()
    await d.act(hello)
    await d.created("reply")
    if end == "replaced" {                        // A new request dropped the reply before it completed.
        try await d.loop.submit("Use a new line")
        await d.settle()
        d.emit(["type":"response.completed","response":["id":"reply"]])
    } else if end != "started" { d.emit(["type":end,"response":["id":"reply"]]) }
    await d.settle()
    #expect(d.ran.count == 1 && d.wire.rows.contains { $0["type"] as? String == "response.created" && $0["matched_create"] as? Bool == true })
    await d.drop()
    #expect(d.seed.contains(warning) && d.seed.contains("typed 5 characters"))
    await d.act(hello)
    #expect(d.ran.count == 1 && d.held == 1)
    try await d.nextInstructionWorks()
}

// The control. A quiet session where the reply completed leaves no line and holds nothing.
@MainActor @Test func aCompletedQuietReplyEndsTheDoubt() async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start()
    await d.act(hello)
    await d.answer("Typed it.")
    await d.drop()
    #expect(!d.seed.isEmpty && !d.seed.contains(warning) && !d.seed.contains("typed 5 characters"))
    await d.act(hello)
    #expect(d.ran.count == 2 && d.held == 0)
    try await d.nextInstructionWorks()
}

// Speech takes away one signal. Citing the screenshot that came with the result still settles it.
@MainActor @Test func aCitedScreenshotStillProvesReceiptAfterSpeech() async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start()
    await d.created("working")
    d.emit(["type":"session.input_transcript.delta","delta":"and make it blue"])
    await d.settle()
    await d.act(hello,response:false)
    await d.act(["do":"key","chord":"down"])
    await d.drop()
    #expect(d.seed.contains("pressed down") && !d.seed.contains("typed 5 characters"))
    await d.act(hello)
    #expect(d.ran.count == 3 && d.held == 0)
    try await d.nextInstructionWorks()
}

// The refusal is a result too. If it is lost with the next connection, the doubt is not.
@MainActor @Test func aLostRefusalLeavesTheActionInDoubt() async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start()
    await d.act(hello)
    for drops in 1...2 {
        await d.drop()
        #expect(d.seed.contains(warning) && d.seed.contains("typed 5 characters"))
        await d.act(hello)
        #expect(d.ran.count == 1 && d.held == drops)
    }
    await d.act(hello)                            // It cites the refusal's screenshot.
    #expect(d.ran.count == 2 && d.held == 2)
    try await d.nextInstructionWorks()
}

// The model saw the refusal and went on, so nothing is left to describe or hold.
@MainActor @Test(arguments:["another action","an answer"])
func aRefusalTheModelReceivedEndsTheDoubt(then: String) async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start()
    await d.act(hello)
    await d.drop()
    try await d.loop.submit("Go on")              // So its answers belong to a request from this Mac.
    await d.settle()
    await d.act(hello)
    #expect(d.held == 1)
    if then == "an answer" { await d.answer("It is already there.") } else { await d.act(["do":"key","chord":"down"]) }
    await d.drop()
    #expect(!d.seed.contains("typed 5 characters"))
    await d.act(hello)
    #expect(d.ran.last?.commands == [.type("hello")] && d.held == 1)
    try await d.nextInstructionWorks()
}

// "hel" then "lo" as two actions. The first is held with a new screenshot. A model that insists
// after seeing it can type both, because one refusal is never a ban.
@MainActor @Test func aSplitRepeatIsHeldAtItsFirstPart() async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start()
    await d.act(hello)
    await d.drop()
    let looks = d.wire.frame
    await d.act(["do":"type","text":"hel"])
    #expect(d.ran.count == 1 && d.held == 1 && d.wire.frame != looks)
    await d.act(["do":"type","text":"hel"])
    await d.act(["do":"type","text":"lo"])
    #expect(d.ran.count == 3 && d.held == 1)
    try await d.nextInstructionWorks()
}

// An approved action goes out again with a wait and Return added. It still needs a new Yes, and
// losing the refusal does not remove that.
@MainActor @Test func anApprovedActionInAnotherShapeStillNeedsANewYes() async throws {
    let d = ResultDesk()
    defer { d.stop() }
    try await d.start(allow:true)
    await d.act(hello,risky:true)
    let more: [Object] = [["do":"wait","ms":100],hello,["do":"key","chord":"return"]]
    for drops in 1...2 {
        await d.drop()
        #expect(d.seed.contains("It needed approval, which is now void"))
        await d.act(more[0],more[1],more[2])
        #expect(d.ran.count == 1 && d.held == drops)
    }
    await d.act(more[0],more[1],more[2])          // The model does not flag it. The ledger still wants a Yes.
    #expect(d.ran.count == 1 && d.held == 3)
    await d.act(more[0],more[1],more[2],risky:true)
    // No approval can cover both an edit and its submission. An isolated
    // repeat still needs fresh review after the earlier approval was lost.
    #expect(d.ran.count == 1 && d.held == 3)
    #expect(!d.wire.rows.contains { $0["type"] as? String == "needs_confirmation" })
    await d.act(more[0],more[1],risky:true)
    #expect(d.ran.count == 2 && d.held == 3)
    #expect(d.wire.rows.contains { $0["type"] as? String == "needs_confirmation" })
    await d.look()
    try await d.nextInstructionWorks()
}
