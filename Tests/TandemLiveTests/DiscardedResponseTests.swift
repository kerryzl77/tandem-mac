import ClockSupport
import CoreGraphics
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive

// The service cannot cancel a response, so one that Tandem has
// dropped keeps streaming and can still make a call. The call never runs. Its output and the log
// said "user_input" although nobody had touched the Mac.
@MainActor private final class Desk: Brain, SessionLog {
    let (events, stream) = AsyncStream<Data>.makeStream(), clock = ManualClock()
    var sent = [Object](), rows = [Object](), ran = [String](), answers = [String]()
    var frames = 0, marks = 0, fails = false
    var holds = false, held: CheckedContinuation<Void,Never>?
    private(set) var brain: LiveBrain!
    private var run: Task<String,Error>?

    init() {
        brain = LiveBrain(transport:self,log:self,capture:{ [unowned self] in
            frames += 1
            return (Frame(id:"f\(frames)",bounds:CGRect(x:0,y:0,width:100,height:100),width:100,height:100),Data([1]),frames)
        },execute:{ [unowned self] act,_ in
            ran.append(String(describing:act.commands))
            if holds { await withCheckedContinuation { held = $0 } }
            return BatchResult([fails ? .failed : .ok])
        },confirm:{ _ in Issue.record("Unexpected review"); return false })
        brain.clock = clock
        brain.onAnswer = { [unowned self] in answers.append($0) }
        run = Task { [brain] in try await brain!.run {} }
        emit(["type":"session.started"])
    }
    func connect(key: String) async throws {}
    func send(_ event: Object) throws { sent.append(event) }
    func write(_ direction: String, _ event: Object) { rows.append(event) }
    func safe(_ text: String) -> String { text }
    func close() { stream.finish() }
    func finish() async { brain.close(); _ = try? await run?.value }

    func emit(_ event: Object) { stream.yield(try! JSONSerialization.data(withJSONObject:event)) }
    func heard(_ words: String) { emit(["type":"session.input_transcript.delta","delta":words]) }
    func delegated(_ id: String) { emit(["type":"session.delegation.created","delegation":["response_id":id]]) }
    func created(_ id: String) { emit(["type":"response.created","response":["id":id]]) }
    func completed(_ id: String) { emit(["type":"response.completed","response":["id":id]]) }
    func reply(_ id: String, _ text: String) {
        emit(["type":"response.output_text.done","response_id":id,"text":text]); completed(id)
    }
    func call(_ id: String, in response: String, _ name: String, _ arguments: String = "{}") {
        emit(["type":"response.output_item.done","response_id":response,
              "item":["type":"function_call","name":name,"call_id":id,"arguments":arguments]])
    }
    func open(_ id: String, in response: String, frame: Int? = nil) {
        call(id,in:response,"act",#"{"frame_id":"f\#(frame ?? frames)","commands":[{"do":"open_app","name":"Claude"}],"effect":"none"}"#)
    }
    // The reader logs an unknown event by name. Then the consumer catches up.
    func drain() async {
        marks += 1
        let mark = "test.mark\(marks)"
        emit(["type":mark])
        for _ in 0..<5000 where !rows.contains(where:{ $0["type"] as? String == mark }) { await Task.yield() }
        for _ in 0..<200 { await Task.yield() }
    }
    func takeover() async throws {
        try brain.pause()
        brain.resume()
        try await brain.reassess()
    }
    var creates: Int { sent.filter { $0["type"] as? String == "response.create" }.count }
    func count(_ type: String) -> Int { rows.filter { $0["type"] as? String == type }.count }
    // The reason in the log and in the output the model reads.
    func reasons(_ id: String) -> [String?] {
        let logged = rows.filter { $0["type"] as? String == "interrupted_call" && $0["call_id"] as? String == id }
            .map { $0["reason"] as? String }
        let read = sent.compactMap { $0["item"] as? Object }.filter { $0["call_id"] as? String == id }.map { item -> String? in
            let text = (item["output"] as? [Object])?.first?["text"] as? String ?? "{}"
            return (try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object)?["reason"] as? String
        }
        return logged + read
    }
    var texts: [String] {
        sent.compactMap { $0["item"] as? Object }.filter { $0["type"] as? String == "message" }
            .flatMap { $0["content"] as? [Object] ?? [] }.compactMap { $0["text"] as? String }
    }
}

// 196–211 s. The words were handed over after the quiet, the model looked and replied, and Live then
// delegated the same words by itself. That response is dropped and its call must not blame the user.
@MainActor @Test func aLateDelegationAfterAHandoffIsDroppedAndSaysSo() async throws {
    let desk = Desk()
    await desk.drain()
    desk.heard("Open Claude")
    await desk.drain()
    desk.clock.advance(.milliseconds(3700))
    await desk.drain()
    desk.clock.advance(.milliseconds(300))
    await desk.drain()
    try #require(desk.count("voice_handoff") == 1 && desk.creates == 1)
    #expect(desk.texts.filter { $0.contains("Open Claude") }.count == 1)
    desk.created("handoff")
    desk.call("see",in:"handoff","look")
    desk.completed("handoff")
    await desk.drain()
    desk.created("after")
    desk.reply("after","Muse is in front.")
    await desk.drain()
    try #require(desk.answers == ["Muse is in front."])
    desk.delegated("late")
    desk.created("late")
    desk.open("dropped",in:"late")
    desk.completed("late")
    await desk.drain()
    desk.clock.advance(.seconds(30))
    await desk.drain()
    #expect(desk.ran.isEmpty && desk.answers.count == 1 && desk.creates == 2)
    #expect(desk.texts.filter { $0.contains("Open Claude") }.count == 1)
    #expect(desk.reasons("dropped") == ["stale_response","stale_response"])
    await desk.finish()
}

// 419–437 s. The model looked for a spoken request. Two orders can then drop the next response.
@MainActor private func afterTheLook(_ desk: Desk, unanswered: Bool, cutIn: Bool = false) async throws {
    await desk.drain()
    if unanswered {
        // The question after an empty reply never gets a response of its own.
        try await desk.brain.submit("Close the notes")
        desk.created("empty")
        desk.reply("empty","")
        await desk.drain()
        try #require(desk.count("empty_reply") == 1)
    }
    if cutIn { try desk.brain.pause(); desk.brain.resume() }
    desk.heard("Open Claude")
    desk.delegated("spoken")
    desk.created("spoken")
    await desk.drain()
    desk.call("see",in:"spoken","look")
    desk.completed("spoken")
    await desk.drain()
    try #require(desk.brain.currentRequest.hasSuffix("Open Claude") && desk.ran.isEmpty)
}

// Live delegates the same words a second time, or the reply comes without an action to vouch for it.
// The retry names the request in the user's words, and nothing in it reads as a takeover.
@MainActor @Test(arguments:["again","unanswered"])
func theRetryAfterADroppedResponseCarriesTheWords(order: String) async throws {
    let desk = Desk()
    try await afterTheLook(desk,unanswered:order == "unanswered")
    let creates = desk.creates
    if order == "again" { desk.delegated("dropped") }
    desk.created("dropped")
    if order == "again" { desk.open("lost",in:"dropped") } else { desk.call("lost",in:"dropped","look") }
    desk.completed("dropped")
    await desk.drain()
    #expect(desk.ran.isEmpty && desk.count("response_retired") == 1)
    desk.clock.advance(.seconds(3))
    await desk.drain()
    #expect(desk.count("merged_retry") == 1 && desk.creates == creates + 1 && desk.answers.isEmpty)
    #expect(desk.texts.filter { $0.contains("Open Claude") }.count == 1)
    #expect(desk.texts.last?.hasSuffix("Open Claude") == true)
    #expect(desk.reasons("lost") == ["stale_response","stale_response"])
    desk.created("retry")
    desk.open("opened",in:"retry")
    desk.completed("retry")
    await desk.drain()
    desk.clock.advance(.seconds(10))
    await desk.drain()
    #expect(desk.ran.count == 1 && desk.count("merged_retry") == 1)
    await desk.finish()
}

// The response to this request's look is matched to the unanswered older check. It cites the frame
// that came with the look, so it knows the newest words, and its action runs the first time.
// "cutIn": the user's hand ended the check before the words. Words spoken since do not cancel it: the model has them
// and decides. The controls cite an older frame, or the user typed or took the Mac since.
@MainActor @Test(arguments:["works","cutIn","oldFrame","newWords","typed","takeover"])
func aReplyToTheNewestResultIsNotDroppedForAnOlderRequest(route: String) async throws {
    let desk = Desk()
    try await afterTheLook(desk,unanswered:true,cutIn:route == "cutIn")
    let creates = desk.creates, frame = desk.frames
    if route == "newWords" { desk.heard("No, open Notes"); desk.delegated("other"); await desk.drain() }
    if route == "typed" { try await desk.brain.submit("No, open Notes") }
    if route == "takeover" { try await desk.takeover() }
    desk.created("reply")
    desk.open("act",in:"reply",frame:route == "oldFrame" ? frame - 1 : route == "takeover" ? desk.frames : frame)
    desk.completed("reply")
    await desk.drain()
    if route == "newWords" {
        #expect(desk.ran.count == 1)
        await desk.finish()
        return
    }
    guard ["works","cutIn"].contains(route) else {
        #expect(desk.ran.isEmpty)
        #expect(desk.reasons("act").allSatisfy { $0 == "stale_response" } && desk.reasons("act").count == 2)
        await desk.finish()
        return
    }
    #expect(desk.ran.count == 1 && desk.creates == creates + 1 && desk.count("merged_retry") == 0)
    // The service may still answer the look by itself. That response saw the older frame.
    desk.created("own")
    desk.open("twice",in:"own",frame:frame)
    desk.completed("own")
    await desk.drain()
    #expect(desk.ran.count == 1)
    desk.created("end")
    desk.reply("end","Claude is open.")
    await desk.drain()
    #expect(desk.answers.last == "Claude is open." && desk.ran.count == 1)
    await desk.finish()
}

// The user's hand, typing or mute really ended this work. Those calls keep their own reason. The control
// is "speech": words end no response that has begun, and they reach the model once.
@MainActor @Test(arguments:["user_input","speech","typed","mute"],["before","during","resumed"])
func aCallCutOffByTheUserKeepsItsReason(reason: String, order: String) async throws {
    let desk = Desk()
    await desk.drain()
    try await desk.brain.submit("Open Claude")
    // "before": the response was running. "during": it began while paused.
    if order != "during" { desk.created("working") }
    await desk.drain()
    if reason == "speech" {
        desk.heard("Then open Notes")
        await desk.drain()
        if order == "during" { desk.created("working"); await desk.drain() }
        desk.open("cut",in:"working")
        desk.completed("working")
        await desk.drain()
        desk.clock.advance(.seconds(4))
        await desk.drain()
        // The typed request's call runs, also when its response begins after the words.
        #expect(desk.ran.count == 1)
        #expect(desk.reasons("cut") == [nil])
        #expect(desk.creates == 2,"\(desk.creates)")
        #expect(desk.sent.filter { String(describing:$0).contains("Then open Notes") }.count == 1)
        await desk.finish()
        return
    }
    try desk.brain.pause(reason:reason)
    if order == "during" { desk.created("working"); await desk.drain() }
    if order == "resumed" { desk.brain.resume(); try await desk.brain.reassess() }
    desk.open("cut",in:"working")
    desk.completed("working")
    await desk.drain()
    #expect(desk.ran.isEmpty)
    #expect(desk.reasons("cut") == [reason,reason])
    await desk.finish()
}

// The user speaks before the response to a typed request begins. That response still counts. The service
// has the words by then, so its answer covers them and nothing is asked again. A result repeats them once.
// The control is "delegated": the service handed the words over, and that response replaced the older one.
@MainActor @Test(arguments:["answer","slow","delegated"])
func wordsBeforeATypedResponseRevokeNothing(route: String) async throws {
    let desk = Desk()
    await desk.drain()
    try await desk.brain.submit("Open Claude")
    desk.heard("Then open Notes")
    await desk.drain()
    if route == "slow" { desk.clock.advance(.seconds(4)); await desk.drain() }
    if route == "delegated" {
        desk.delegated("spoken")
        desk.created("spoken")
        desk.reply("spoken","Notes is open.")
        await desk.drain()
    }
    desk.created("typed")
    if route == "answer" { desk.reply("typed","Claude is open.") }
    else { desk.open("typedCall",in:"typed"); desk.completed("typed") }
    await desk.drain()
    for _ in 0..<6 { desk.clock.advance(.seconds(1)); await desk.drain() }
    #expect(desk.ran.count == (route == "slow" ? 1 : 0))
    if route == "answer" { #expect(desk.answers == ["Claude is open."]) }
    if route == "delegated" { #expect(desk.reasons("typedCall") == ["stale_response","stale_response"]) }
    else { #expect(desk.sent.filter { String(describing:$0).contains("Then open Notes") }.count == (route == "slow" ? 1 : 0)) }
    if route == "answer" { #expect(desk.creates == 1) }
    await desk.finish()
}

// The same after a takeover, when the user speaks before or while the response to Tandem's note is open.
// "claimed": Live has announced that response and it has not begun. What it does counts. A result repeats
// the words once. An answer covers them if its response began after them, or else they are handed over
// once. The controls: a new delegation or typed text really replaces it.
@MainActor @Test(arguments:["pending","claimed","started"],["act","stop","text","replaced","typed"])
func wordsOverTheTakeoverNoteRevokeNothing(stage: String,output: String) async throws {
    let desk = Desk()
    await desk.drain()
    try await desk.brain.submit("Open Claude")
    desk.created("working")
    await desk.drain()
    try await desk.takeover()
    desk.completed("working")
    await desk.drain()
    try #require(desk.creates == 2)
    if stage == "claimed" { desk.delegated("note") }
    if stage == "started" { desk.created("note") }
    await desk.drain()
    desk.heard("Then open Notes")
    await desk.drain()
    if output == "replaced" { desk.delegated("newer"); await desk.drain() }
    if output == "typed" {      // As the app does it: the open work ends first.
        try desk.brain.yieldToTypedRequest()
        try await desk.brain.submit("Open Maps")
        await desk.drain()
    }
    if stage != "started" { desk.created("note") }
    switch output {
    case "text": desk.reply("note","Claude is open.")
    case "stop": desk.call("halt",in:"note","stop"); desk.completed("note")
    default: desk.open("act",in:"note"); desk.completed("note")
    }
    await desk.drain()
    if ["replaced","typed"].contains(output) {
        #expect(desk.ran.isEmpty)
        #expect(desk.reasons("act") == Array(repeating:output == "typed" && stage != "pending" ? "typed" : "stale_response",count:2))
        await desk.finish()
        return
    }
    #expect(desk.ran.count == (output == "act" ? 1 : 0))
    #expect(desk.answers == (output == "text" ? ["Claude is open."] : []))
    #expect(desk.count("interrupted_call") == 0)
    if output == "stop" { #expect(desk.count("stop_request") == 1) }
    if output != "text" { desk.created("end"); desk.reply("end","Ready."); await desk.drain() }
    for _ in 0..<6 { desk.clock.advance(.seconds(1)); await desk.drain() }
    let told = output == "act" || output == "text" && stage == "started" ? 1 : 0
    #expect(desk.sent.filter { String(describing:$0).contains("Then open Notes") }.count == told)
    #expect(desk.count("voice_handoff") == (output == "text" ? told : 0))
    #expect(desk.answers == [output == "text" ? "Claude is open." : "Ready."])
    await desk.finish()
}

// Live makes a response from the user's newer words while an older one is still open. That one replaces
// the calls the older one had not sent. An answer to the words before them still reaches the user.
// The control is "arrived": a call sent before the words is finished.
@MainActor @Test(arguments:["act","look","text","unnamedText","unnamedAct","arrived"])
func aNewerResponseReplacesCallsAndNoAnswer(late: String) async throws {
    let desk = Desk()
    await desk.drain()
    try await desk.brain.submit("Open Claude")
    desk.created("old")
    if late == "arrived" { desk.open("act",in:"old"); await desk.drain() }
    desk.heard("What time is it?")
    desk.delegated("new")
    await desk.drain()
    switch late {
    case "text": desk.reply("old","Claude is open.")
    case "unnamedText": desk.emit(["type":"response.output_text.done","text":"Claude is open."]); desk.emit(["type":"response.completed"])
    case "unnamedAct": desk.emit(["type":"response.output_item.done","item":["type":"function_call","name":"act","call_id":"act",
        "arguments":#"{"frame_id":"f1","commands":[{"do":"open_app","name":"Claude"}],"effect":"none"}"#]]); desk.emit(["type":"response.completed"])
    case "look": desk.call("act",in:"old","look"); desk.completed("old")
    case "act": desk.open("act",in:"old"); desk.completed("old")
    default: desk.completed("old")
    }
    await desk.drain()
    let answered = late == "text" || late == "unnamedText"
    #expect(desk.ran.count == (late == "arrived" ? 1 : 0))
    #expect(desk.answers == (answered ? ["Claude is open."] : []))
    if !answered, late != "arrived" { #expect(desk.reasons("act") == ["stale_response","stale_response"]) }
    let before = desk.ran.count
    desk.created("new")
    desk.open("clock",in:"new")
    desk.completed("new")
    await desk.drain()
    #expect(desk.ran.count == before + 1)
    desk.created("end")
    desk.reply("end","Nine.")
    await desk.drain()
    #expect(desk.answers.last == "Nine." && desk.answers.count == (answered ? 2 : 1))
    for _ in 0..<6 { desk.clock.advance(.seconds(1)); await desk.drain() }
    #expect(desk.count("voice_handoff") == 0 && desk.answers.count == (answered ? 2 : 1))
    await desk.finish()
}

// The user spoke and then used the Mac. The use of the Mac ended the action, and the note says so.
@MainActor @Test func aTakeoverAfterWordsIsNamedAsTheCause() async throws {
    let desk = Desk()
    await desk.drain()
    try await desk.brain.submit("Open Claude")
    desk.holds = true
    desk.created("working")
    desk.open("cut",in:"working")
    await desk.drain()
    try #require(desk.held != nil)
    desk.heard("Then open Notes")
    await desk.drain()
    try desk.brain.pause()
    desk.held?.resume()
    await desk.drain()
    desk.brain.resume()
    try await desk.brain.reassess()
    let note = desk.rows.compactMap { $0["takeover"] as? Object }.last, state = note?["state"] as? String ?? ""
    #expect(state.hasPrefix("The user spoke, then used the Mac, and the action was interrupted."),"\(state)")
    #expect(state.contains("Then open Notes"))
    #expect(desk.reasons("cut") == ["user_input","user_input"])
    await desk.finish()
}

// A takeover long past does not explain a response dropped after it.
@MainActor @Test func anOldTakeoverDoesNotLabelALaterDrop() async throws {
    let desk = Desk()
    await desk.drain()
    try await desk.brain.submit("Open Claude")
    await desk.drain()
    try await desk.takeover()
    desk.created("old")
    desk.completed("old")
    desk.created("fresh")
    desk.reply("fresh","Claude is open.")
    await desk.drain()
    try #require(desk.answers.count == 1)
    desk.delegated("late")
    desk.created("late")
    desk.open("dropped",in:"late")
    desk.completed("late")
    await desk.drain()
    #expect(desk.ran.isEmpty && desk.reasons("dropped") == ["stale_response","stale_response"])
    await desk.finish()
}
