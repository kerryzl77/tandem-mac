import ApplicationServices
import ClockSupport
import CoreGraphics
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// What may a new connection send after the old one was lost? The product's loop, brain, ledger and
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
    var message = "See you at lunch"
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
                loop.reviewSource = "countdown"
                return true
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
                    if approved, let command = act.commands[0] {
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
    // The service answers the app's question after a loss first, also when a newer typed request has replaced it.
    func olderReply() async throws {
        calls += 1
        let count = answers.count
        wire.emit(["type":"response.created","response":["id":"older\(calls)"]])
        wire.emit(["type":"response.output_text.done","response_id":"older\(calls)","text":"One moment."])
        wire.emit(["type":"response.completed","response":["id":"older\(calls)"]])
        try await drain()
        #expect(answers.count == count)
    }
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


private let click = #"{"do":"click","x":20,"y":20}"#
private let other = #"{"do":"type","text":"ORCHID"}"#
private let submit = #","effect":"external","send":{"authority":"ordinary","kind":"message","recipient":"Robin","body":"See you at lunch"}"#

private func batch(_ commands: [String], _ fields: String = #""effect":"none""#) throws -> Act {
    try JSONDecoder().decode(Act.self,from:Data(#"{"frame_id":"f","commands":[\#(commands.joined(separator:","))],\#(fields)}"#.utf8))
}

// The result of one click was never proved to have arrived. The next requested send must still get
// its card, once, whatever ended the connection and whether the user spoke or typed.
@MainActor @Test(arguments:["none","drop","urgent","idleSpoken","idleTyped"])
func aFinishedClickBeforeARenewalDoesNotHoldTheNextSend(_ loss: String) async throws {
    let t = Rig()
    try await t.start()
    if loss == "idleTyped" { try await t.loop.submit("Open the thread") } else { try await t.say("Open the thread") }
    let id = loss == "idleTyped" ? nil : try await t.delegate()
    if loss == "urgent" { try t.fill(to:111) }
    let shown = try await t.act(click,in:id,waits:loss != "urgent")
    try #require(shown.contains("succeeded"))
    switch loss {
    case "drop": try await t.drop()
    case "urgent": try await t.opened(2)
    case "idleSpoken","idleTyped":
        try await t.answer()
        try t.fill(to:96)
        try #require(t.brain.settled && t.brain.history.due)
        t.loop.considerRenewal()
        try await t.opened(2)
    default: break
    }
    try #require(t.wires.count == (loss == "none" ? 1 : 2))
    let uncertain = ["drop","urgent","idleSpoken"].contains(loss)
    #expect(t.loop.ledger.entries.map(\.state) == [uncertain ? .uncertain : loss == "none" ? .finished : .delivered])
    if loss == "urgent" { try await t.answer("Opened") }
    try await t.say("Tell Robin see you at lunch")
    let request = try await t.delegate()
    let told = try await t.act(#"{"do":"key","chord":"return"}"#,extra:submit,in:request)
    #expect(told.contains("succeeded"),"\(told.prefix(300))")
    #expect(t.cards.count == 1 && t.log.presses == 1)
    #expect(t.cards.first?.contains("already posted") != true)
    await t.finish()
}

// Whatever was lost, reported or not, the next send opens its card on the first proposal.
@MainActor @Test(arguments:["known","cutOff","approved","submission","draftEdit","partial","interrupted","skippedTail","unknownStatus",
                            "twelve","thirteen","truncated","lateFinish","staleFrame","noAct","returnApproved",
                            "scroll","longText","shortcut","returnKey","typedReturn","clickThenKey"])
func onlyAReportedResultReleasesTheTimer(_ route: String) async throws {
    let t = Rig()
    try await t.start()
    try await t.loop.submit("Prepare the page")
    func note(_ id: String, _ act: Act, _ result: BatchResult?, approved: Bool = false) {
        t.loop.ledger.begin(callID:id,act:act,task:nil,needsApproval:approved)
        if let result { t.loop.ledger.finish(callID:id,result:result) }
    }
    let one = try batch([click]), ok = BatchResult([.ok]), old = t.newest
    switch route {
    case "cutOff":
        t.hangs = true
        t.wire.emit(["type":"response.created","response":["id":"cut"]])
        t.wire.emit(["type":"response.output_item.done","response_id":"cut","item":["type":"function_call","name":"act",
            "arguments":#"{"frame_id":"\#(t.newest)","effect":"none","commands":[\#(click)]}"#,"call_id":"cut"]])
        try await t.until("the click began") { t.wire.executed.count == 1 }
    case "approved": note("a",one,ok,approved:true)
    case "returnApproved": note("a",try batch([#"{"do":"key","chord":"return"}"#]),ok,approved:true)
    case "submission": note("a",try batch([click],#""effect":"external","send":{"authority":"ordinary","kind":"message","recipient":"Robin"}"#),ok)
    case "draftEdit": note("a",try batch([click],#""effect":"none","send":{"authority":"ordinary","kind":"edit","recipient":"Robin"}"#),ok)
    case "partial": note("a",try batch([click,click]),BatchResult([.ok,.failed]))
    case "interrupted": note("a",one,BatchResult([.interrupted]))
    case "skippedTail": note("a",try batch([click,click]),BatchResult([.ok,.skipped]))
    case "unknownStatus": note("a",try batch([click,click]),ok)
    case "twelve","thirteen":
        for n in 1...(route == "twelve" ? 12 : 13) { note("a\(n)",try batch([#"{"do":"click","x":\#(n),"y":5}"#]),ok) }
    case "truncated":
        for n in 1...12 { note("a\(n)",try batch((1...10).map { #"{"do":"click","x":\#(n),"y":\#($0)}"# }),BatchResult(Array(repeating:.ok,count:10))) }
    case "lateFinish": note("a",one,nil)
    case "scroll": note("a",try batch([#"{"do":"scroll","x":5,"y":5,"dy":40}"#]),ok)
    case "longText": note("a",try batch([click,#"{"do":"type","text":"First\n\nSecond"}"#]),BatchResult([.ok,.ok]))
    // Nothing checked what these keys did. A shortcut can send in many apps.
    case "shortcut": note("a",try batch([#"{"do":"key","chord":"cmd+shift+d"}"#]),ok)
    case "returnKey": note("a",try batch([#"{"do":"key","chord":"return"}"#]),ok)
    case "typedReturn": note("a",try batch([#"{"do":"type","text":"See you\n"}"#]),ok)
    case "clickThenKey": note("a",try batch([click,#"{"do":"key","chord":"space"}"#]),BatchResult([.ok,.ok]))
    default: note("a",one,ok)
    }
    try await t.drop(dead:route == "cutOff")
    let seed = t.seeds.last?.first { $0.contains("on this Mac") || $0.contains("this Mac has no recorded outcome") }
    try #require(seed != nil)
    // Nothing is cut off, however much ran.
    #expect(seed?.hasSuffix("…") == false)
    if route == "truncated" { #expect(seed?.components(separatedBy:"a click").count == 121) }
    if route == "lateFinish" { t.loop.ledger.finish(callID:"a",result:ok) }
    if route != "noAct" { try await t.act(other,frame:route == "staleFrame" ? old : nil) }
    try await t.loop.submit("Tell Robin see you at lunch")
    #expect(await t.send() == .approved)
    #expect(t.cards.count == 1 && t.cards.first?.contains("already posted") == false)
    await t.finish()
}

// The same click after a loss runs at once. The note alone tells the model that it ran before.
@MainActor @Test func aReleasedClickIsStillHeldOnce() async throws {
    let t = Rig()
    try await t.start()
    try await t.loop.submit("Prepare the page")
    try await t.act(click)
    try await t.drop()
    #expect(t.seeds.last?.contains { $0.contains("a click (succeeded)") } == true)
    let ran = t.wire.executed.count
    #expect(try await t.act(click).contains("succeeded"))
    #expect(t.wire.executed.count == ran + 1)
    await t.finish()
}

// Speech, another lost link or a late callback prove nothing: the next connection gets the note.
// An answer to a picture sent after the note proves it, so the note is not repeated. The first act
// of every connection runs.
@MainActor @Test(arguments:["dropBeforeAct","dropAfterSpeech","dropAfterAnswer","endsAfterAnswer","endsAtOnce","lateCallback"])
func onlyACitedFrameProvesTheNote(_ route: String) async throws {
    let t = Rig()
    try await t.start()
    try await t.loop.submit("Prepare the page")
    try await t.act(click)
    try await t.drop()
    switch route {
    case "dropAfterSpeech":
        try await t.say("How is it going")
        _ = try await t.delegate()
    case "dropAfterAnswer","endsAfterAnswer":
        try await t.loop.submit("How is it going?")
        try await t.olderReply()
        try await t.look()
        try await t.answer()
    case "lateCallback": t.brains[0].onDelivered?(99)
    default: break
    }
    if route.hasPrefix("ends") {
        await t.finish()
        #expect(t.log.count("connection_ended") == 1)
        return
    }
    #expect(t.seeds.last?.contains { $0.contains("a click (succeeded)") } == true)
    if route != "lateCallback" { try await t.drop() }
    #expect(t.seeds.last?.contains { $0.contains("a click (succeeded)") } == (route != "dropAfterAnswer"),"\(t.seeds.last ?? [])")
    try await t.loop.submit("Go on")
    // An answered request asks nothing after a loss, and spoken words are handed over after the quiet.
    if !["dropAfterAnswer","dropAfterSpeech"].contains(route) { try await t.olderReply() }
    #expect(try await t.act(other).contains("succeeded"))
    await t.finish()
}

// Each connection is told what the last one did not prove, once, and never held. Its first act cites
// a picture sent after the note, so the note has been read. That act's own result has no proof yet.
@MainActor @Test func aSecondLossNeedsItsOwnProof() async throws {
    let t = Rig()
    try await t.start()
    try await t.loop.submit("Prepare the page")
    try await t.act(click)
    for n in 0..<3 {
        try await t.drop()
        let seed = t.seeds.last?.joined(separator:"\n") ?? ""
        #expect(seed.contains("a click (succeeded)") == (n == 0),"\(seed)")
        #expect(seed.components(separatedBy:"“ORCHID” (succeeded)").count == (n == 0 ? 1 : 2),"\(seed)")
        #expect(try await t.act(other).contains("succeeded"))
    }
    #expect(await t.send() == .approved)
    await t.finish()
}

// The press ran and its result was lost.
@MainActor @Test(arguments:["same","reworded","rewordedTwice","delivered","newRequest","newText","repeat"])
func aLostSendAndTheNextProposal(_ next: String) async throws {
    let t = Rig(), warning = "already posted"
    try await t.start()
    try await t.loop.submit("Tell Rowan I am ready at 3")
    let act = try batch([#"{"do":"key","chord":"return"}"#],#""effect":"external","send":{"authority":"ordinary","kind":"assistant","recipient":"Rowan"}"#)
    func press() async throws {
        try #require(t.loop.guardEffect(act,approved:true) == nil)
        try await t.executor.execute(.key(["return"]),mapping:t.map,ticket:t.executor.generation)
        var result = BatchResult([.ok])
        result.press = 0
        t.loop.effectFinished(result)
        t.brain.onApprovedBatchEnd?()
    }
    #expect(await t.send() == .approved)
    try await press()
    try #require(t.log.presses == 1 && t.cards.count == 1)
    if next != "delivered" {
        try await t.drop()
        #expect(t.loop.ledger.entries.map(\.state) == [.uncertain])
        try await t.act(other)
    }
    switch next {
    case "same":
        #expect(await t.send() == .approved)
        #expect(t.cards.count == 2 && t.cards[1].contains(warning))
    case "reworded","rewordedTwice","delivered":
        t.draft = "Ready at 3 pm."
        #expect(await t.send() == .approved)
        #expect(t.cards.count == 2 && !t.cards[1].contains(warning))
        try await press()
        #expect(t.log.presses == 2)
        if next == "rewordedTwice" {
            t.draft = "Ready at three."
            #expect(await t.send() == .approved)
            #expect(t.cards.count == 3 && !t.cards[2].contains(warning))
        }
    case "newRequest":
        try await t.loop.submit("Is it sent?")
        #expect(await t.send() == .approved)
        #expect(t.cards.count == 2 && t.cards[1].contains(warning))
    case "newText":
        // A new request for a different message is ordinary work.
        try await t.loop.submit("Tell Rowan lunch is at noon")
        t.draft = "Lunch is at noon."
        #expect(await t.send() == .approved)
        #expect(t.cards.count == 2 && !t.cards[1].contains(warning))
    default:
        try await t.loop.submit("Send it again")
        #expect(await t.send("repeat") == .approved)
        #expect(t.cards.count == 2 && t.cards[1].contains(warning))
    }
    await t.finish()
}
