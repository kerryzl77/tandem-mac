import ApplicationServices
import ClockSupport
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// Spec 4.2 and 9.2 in a random but fixed order. Several requests, each with looks, clicks, sends, losses and losses at
// an open card, ended by a text reply or by Stop. The expected number of questions to the model is counted here from the
// spec alone: one after a loss, one reminder after a text reply if nothing has run since the loss, and none otherwise.
private struct Dice { var state: UInt64
    mutating func roll(_ n: Int) -> Int { state = state &* 6364136223846793005 &+ 1442695040888963407; return Int((state >> 33) % UInt64(n)) }
    mutating func pick<T>(_ list: [T]) -> T { list[roll(list.count)] }
}
// The product's loop, brain, review and executor over a world of two windows. No Controller and no panel: the card is five seconds on the clock.
@MainActor private final class OrderBench {
    let world = PolicyWorld(), t: Talk, bridge: ToolBridge
    var cards = 0, open = false, loseResult = false, stopped = false
    private var calls = 0
    init() {
        let world = world
        t = Talk(poster:world)
        t.loop.describeConfirmation = true
        func hit(_ p: CGPoint) -> ClickTarget? {
            let spot = world.spot(p)
            return ClickTarget(app:world.place.app,window:world.place.title,role:spot == nil || spot == .canvas ? "AXGroup" : spot == .field ? "AXTextArea" : "AXButton",
                               label:spot.map(world.name) ?? "",windowID:world.place.window)
        }
        bridge = ToolBridge(executor:t.reviewExecutor,layout:{ [world.screen] },front:{ world.place.pid },appName:{ world.place.app },
            targetAt:hit,messageField:{ point in point.map { world.spot($0) == .field } ?? true },
            focus:{ ("AXTextArea","Message " + world.place.to,world.place.title) },draft:{ world.body })
        bridge.readActivation = { _,_ in DesktopSafety.Activation(window:world.window) }
        bridge.readEditor = { .init(field:PolicyWorld.element(500+world.place.window),window:world.window,title:world.place.title,document:"") }
        t.loop.onStop = { [unowned self] _ in stopped = true }
    }
    var posts: Int { world.posts.count }
    private func wire() {
        t.line.legacyActions = false
        t.loop.enableTakeover(t.brain,bridge:bridge)
        t.brain.onAct = t.loop.onAct
        t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned self] _ in
            cards += 1; open = true
            defer { open = false }
            t.loop.reviewShown(timed:t.loop.timedReview)
            guard t.loop.timedReview, (try? await t.clock.sleep(until:t.clock.now + .seconds(t.loop.reviewSeconds))) != nil else { return false }
            t.loop.reviewSource = "countdown"
            return true
        }
    }
    func start(_ request: String) async throws {
        try await t.start()
        wire()
        t.loop.onReady?()
        t.dispatch = { [unowned self] act,approved in
            guard (try? t.loop.checkInput()) != nil else { return BatchResult([.interrupted]) }
            if let held = t.loop.guardEffect(act,approved:approved) { return held }
            let result = await bridge.run(act,ticket:t.reviewExecutor.generation,confirmed:approved)
            t.loop.effectFinished(result)
            if loseResult { loseResult = false; t.line.close() }
            return result
        }
        try await t.loop.submit(request)
        try await t.until("the first request") { t.line.creates > 0 }
        try await t.drain()
    }
    func pass(_ ms: Int) async {
        var left = ms
        while left > 0 {
            let step = ms - left < 7000 ? min(50,left) : min(500,left)
            left -= step
            t.clock.advance(.milliseconds(step)); for _ in 0..<30 { await Task.yield() }
        }
    }
    func look(in response: String? = nil) async throws {
        calls += 1
        let call = "look\(calls)", id = response ?? call, line = t.line
        t.created(id)
        line.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":"look","call_id":call,"arguments":"{}"]])
        line.emit(["type":"response.completed","response":["id":id]])
        try await t.until("the look") { line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == call } }
        try await t.drain()
    }
    // `cut`: the connection ends this long after the card opened.
    func act(_ command: Object,send: Bool = false,cut: Int? = nil) async throws {
        calls += 1
        let call = "act\(calls)", line = t.line, ended = t.log.count("connection_ended"), had = cards, losing = loseResult || cut != nil
        bridge.record(id:"f_\(line.frames)",mapping:Mapping(shotW:100,shotH:100,display:world.screen))
        var packet: Object = ["frame_id":"f_\(line.frames)","commands":[command],"effect":send ? "external" : "none"]
        if send { packet["send"] = ["kind":"message","authority":"ordinary","recipient":world.place.to,"body":world.body] as Object }
        t.created(call)
        line.emit(["type":"response.output_item.done","response_id":call,"item":["type":"function_call","name":"act","call_id":call,
            "arguments":String(decoding:try JSONSerialization.data(withJSONObject:packet),as:UTF8.self)]])
        line.emit(["type":"response.completed","response":["id":call]])
        if send { try await t.until("the card") { open && cards == had+1 } }
        if let cut { await pass(cut); line.close() } else if send { await pass(5000) }
        if losing { try await t.until("gap") { t.log.count("connection_ended") > ended } }
        else { try await t.until("result of " + call) { line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == call } }; try await t.drain() }
    }
    static func press(_ key: Bool) -> Object { key ? ["do":"key","chord":"return"] : PolicyBench.click(.send) }
    // The service first ends a response that Stop left open, then answers what is asked now.
    func reply(_ text: String) async throws {
        let before = t.answers.count
        for _ in 0..<max(1,t.line.owed) where t.answers.count == before {
            calls += 1
            let id = "say\(calls)"
            t.created(id)
            t.line.emit(["type":"response.output_text.done","response_id":id,"text":text])
            t.line.emit(["type":"response.completed","response":["id":id]])
            try await t.drain()
        }
        if t.answers.count == before { throw Failure("No answer reached the user") }
    }
    func ask(_ words: String,typed: Bool) async throws {
        if typed { let before = t.line.creates; try await t.loop.submit(words); try await t.until("a request") { t.line.creates > before }; try await t.drain(); return }
        calls += 1
        try await t.say(" " + words); t.delegate("ask\(calls)"); try await t.drain(); await pass(1000)
        try await look(in:"ask\(calls)")
    }
    func reconnected(_ count: Int) async throws {
        try await t.until("gap") { t.log.count("connection_ended") >= count }
        for _ in 0..<40 where t.lines.count == count { t.clock.advance(.seconds(1)); for _ in 0..<60 { await Task.yield() } }
        try await t.until("connection") { t.lines.count == count+1 }
        wire()
        t.line.emit(["type":"session.started"])
        try await t.until("first frame") { t.line.frames > 0 }
        wire()
        try await t.drain()
    }
}
@MainActor @Test(arguments:[601...640,641...680,681...720])
func aRequestIsContinuedAndRemindedOnce(seeds: ClosedRange<Int>) async throws { for seed in seeds { try await order(seed) } }
@MainActor private func order(_ seed: Int) async throws {
    var dice = Dice(state:UInt64(seed) &* 7919)
    let b = OrderBench(), t = b.t, w = b.world
    var trace = [String](), failed = false, posts = 0, clicks = 0, text = 0
    func check(_ ok: Bool,_ what: String) {
        if !ok, !failed { failed = true; print("ORDER seed \(seed) \(what) after \(trace.joined(separator:" > "))") }
        #expect(ok,"seed \(seed): \(what) after \(trace.joined(separator:" > "))")
    }
    func creates() -> Int { t.lines.map(\.creates).reduce(0,+) }
    func still() { check(b.posts == posts && w.touched.count { $0 != .send } == clicks,"input ran by itself: \(b.posts) of \(posts) sends, \(w.touched.count { $0 != .send }) of \(clicks) clicks") }
    try await b.start("Read the thread"); try await b.look(); try await b.reply("It is open.")
    for number in 1...4 {
        await b.pass(90_000)
        let words = "Look after list number \(number)."
        // What the spec needs to know of this request.
        var lost = false, ran = false, reminded = false, losses = 0
        func survived(_ count: Int) async throws {
            try await b.reconnected(count); await b.pass(9000)
            (lost,ran) = (true,false); losses += 1
            check(t.line.creates == 1,"\(t.line.creates) questions after the loss")
            check(t.line.messages.filter { $0.contains("The service connection was replaced while this request was in progress. The request is still open.") }.count == 1,"no single continuation message")
            check(t.line.frames > 0,"no fresh screenshot after the loss")
            still()
        }
        do {
            let typed = dice.roll(2) == 0
            trace.append(typed ? "typed" : "spoken")
            try await b.ask(words,typed:typed)
            for _ in 0..<dice.roll(5) {
                let step = dice.pick(["look","click","send","drop","drop","card, drop","card, drop","press, drop","reminder first"])
                if step.hasSuffix("drop"), losses == 2 { continue }
                trace.append(step)
                switch step {
                case "look": try await b.look()
                case "click": try await b.look(); try await b.act(PolicyBench.click(.other)); clicks += 1; ran = true; still()
                case "send":
                    text += 1; try await b.look(); w.body = "message \(text)"; let cards = b.cards
                    try await b.act(OrderBench.press(dice.roll(2) == 0),send:true); posts += 1; ran = true
                    check(b.cards == cards+1,"the send had \(b.cards-cards) cards"); still()
                case "drop": let count = t.lines.count; t.line.close(); try await survived(count)
                case "card, drop":
                    text += 1; try await b.look(); w.body = "message \(text)"; let count = t.lines.count, cards = b.cards, ms = 100+100*dice.roll(48)
                    try await b.act(OrderBench.press(dice.roll(2) == 0),send:true,cut:ms)
                    try await survived(count); check(b.cards == cards+1 && !b.open,"the old card came back at \(ms)")
                case "press, drop":
                    text += 1; try await b.look(); w.body = "message \(text)"; let count = t.lines.count
                    b.loseResult = true; try await b.act(OrderBench.press(dice.roll(2) == 0),send:true); posts += 1
                    try await survived(count)
                default:                            // The text reply comes, the reminder follows, and the work goes on.
                    guard lost, !ran, !reminded else { trace[trace.count-1] = "-"; continue }
                    let before = creates(), frames = t.line.frames
                    try await b.reply("I will."); await b.pass(9000)
                    check(creates() == before+1,"\(creates()-before) reminders"); check(t.line.frames > frames,"the reminder has no fresh screenshot")
                    check(t.line.messages.last?.contains(words) == true,"the reminder lacks the request")
                    reminded = true
                }
            }
            let before = creates(), ending = dice.pick(["text","text","text","stop","newer words"])
            trace.append(ending)
            if ending == "stop" {
                _ = t.loop.stopTask(control:.button); await b.pass(25_000)
                check(creates() == before,"\(creates()-before) questions after Stop")
            } else if ending == "newer words" {
                // They arrive with the end of the reply, before or while a reminder is made. The model gets them once, whole, and the old loss is over.
                let newer = "Take list \(number) from the archive instead."
                t.created("last\(number)")
                t.line.emit(["type":"response.output_text.done","response_id":"last\(number)","text":"Okay."])
                t.line.emit(["type":"response.completed","response":["id":"last\(number)"]])
                for _ in 0..<dice.pick([0,1,5,40]) { await Task.yield() }
                try await t.say(" " + newer)
                await b.pass(9000)
                check(t.line.messages.contains { $0.contains(newer) },"the newer words did not reach the model")
                var asked = 0
                while t.line.owed > 0, asked < 5 { asked += 1; try await b.reply("Fine."); await b.pass(9000) }
                check((1...2).contains(asked),"\(asked) questions with the newer words")
                await b.pass(16_000); check(t.line.owed == 0,"one more question at rest")
            } else {
                try await b.reply("Okay."); await b.pass(25_000)
                let due = lost && !ran && !reminded ? 1 : 0
                check(creates()-before == due,"\(creates()-before) reminders, \(due) expected")      // One for each request, also after a second loss.
                if creates() > before {
                    let seen = creates()
                    check(t.line.messages.last?.contains(words) == true,"the reminder lacks the request")
                    try await b.reply("Okay, as before."); await b.pass(25_000)
                    check(creates() == seen,"\(creates()-seen) questions after the reply to the reminder")
                }
            }
            still(); check(!b.stopped,"the session ended")
        } catch { check(false,"\(error)"); await t.finish(); return }
    }
    // The next request works at the first try.
    do {
        try await b.ask("Tell Robin hello.",typed:false); w.body = "the last one"; let cards = b.cards
        try await b.act(OrderBench.press(dice.roll(2) == 0),send:true)
        check(b.posts == posts+1 && b.cards == cards+1,"the next request was not sent at the first try")
    } catch { check(false,"the next request: \(error)") }
    await t.finish()
}

// 4.2.3, first condition: Tandem had to send THIS request again after a response to it was discarded. Words that no
// response was ever given are sent for the first time after a touch. A touch by itself brings no reminder.
@MainActor @Test(arguments:["new words in the pause, an act was cut","new words during the act, then the touch","words, touched at once","new words in the pause, nothing was open",
                            "the response to the words was cut"])
func onlyARequestThatWasSentAgainIsReminded(when: String) async throws {
    let b = PolicyBench(), t = b.t, words = "Tell me the name of the document."
    try await b.start("Read the thread"); try await b.look(); try await b.reply("It is open.")
    let ordinary = t.dispatch
    var held = false, inside = false
    if when.contains("act") {
        held = true
        t.dispatch = { act,approved in inside = true; while held { await Task.yield() }; return await ordinary!(act,approved) }
        _ = try b.queue([[PolicyBench.click(.other)]],in:"busy")
        try await t.until("the act") { inside }
    }
    if when.hasPrefix("new words during") || when.hasPrefix("words") || when.hasPrefix("the response") { try await t.say(" " + words) }
    if when.hasPrefix("the response") { t.delegate("cut"); t.created("cut"); await b.settle() }
    let before = t.line.creates
    b.input(.mouseDown); await b.pass(50); b.input(.mouseUp); held = false; await b.settle()
    if when.contains("in the pause") { try await t.say(" " + words) }
    for _ in 0..<60 where t.line.creates == before { await b.pass(250) }
    await b.pass(2000)
    #expect(t.line.creates == before+1,"\(when): \(t.line.creates-before) requests after the touch")
    let asked = t.line.creates
    try await b.reply("It is called Plan."); await b.pass(20_000)
    let more = t.line.creates-asked, text = t.line.messages.last ?? ""
    print("TOUCH \(when) | \(more) more | \(more > 0 ? String(text.replacingOccurrences(of:"\n",with:" / ").prefix(420)) : "")")
    #expect(more == (when.hasPrefix("the response") ? 1 : 0),"\(when): \(more) more questions after the answer")
    await b.end()
}

// One reminder for a request in the whole session, whatever interrupts it again after the reminder, and however it was
// first heard. The user's own next request starts afresh.
@MainActor @Test(arguments:["typed","heard only","answered by a look","in two parts around a drop"],["a drop","a touch","a full history"])
func aRequestHasOneReminderInAll(route: String,first: String) async throws {
    for then in ["a drop","a touch","a touch and a drop","a full history"] { try await oneReminder(route,first,then) }
}
@MainActor private func oneReminder(_ route: String,_ first: String,_ then: String) async throws {
    let b = PolicyBench(), t = b.t, words = "Tell me the name of the document."
    let note = "This request was interrupted and sent again", name = "\(route), \(first), then \(then)"
    func reminders() -> Int { t.lines.flatMap(\.messages).filter { $0.contains(note) }.count }
    func cut(_ how: String) async throws {
        for part in how == "a touch and a drop" ? ["a touch","a drop"] : [how] {
            let count = t.lines.count
            switch part {
            case "a touch":
                // The model's response had begun, and the touch leaves it unused.
                if t.line.owed > 0 { t.created("cut\(t.line.sent.count)"); await b.settle() }
                b.input(.mouseDown); await b.pass(50); b.input(.mouseUp); await b.pass(8000)
            case "a full history":
                t.line.emit(["type":"error","error":["message":"Backend response input history is limited to 128 items."]])
                try await b.reconnected(count); await b.pass(8000)
            default: t.line.close(); try await b.reconnected(count); await b.pass(8000)
            }
        }
    }
    try await b.start("Read the thread"); try await b.look(); try await b.reply("It is open.")
    switch route {
    case "typed": try await b.ask(words,typed:true)
    case "heard only": try await t.say(" " + words)
    case "answered by a look": try await b.next(" " + words)
    default:
        try await t.say(" Tell me the name"); let count = t.lines.count; t.line.close(); try await b.reconnected(count)
        try await t.say(" of the document."); await b.pass(8000)
    }
    try await cut(first)
    // The model answers in text every time it is asked. Between two answers the work is interrupted again.
    for round in 0..<6 where t.line.owed > 0 {
        let before = reminders()
        try await b.reply("I will look."); await b.pass(1500)
        if reminders() > before, round < 5 { try await cut(then) }
    }
    await b.pass(20_000)
    #expect(reminders() <= 1,"\(name): \(reminders()) reminders")
    #expect(first == "a touch" && route == "heard only" || reminders() == 1,"\(name): no reminder")
    #expect(t.line.owed == 0 && b.posts == 0,"\(name): \(t.line.owed) requests stay open")
    // A question of the user's own that nothing interrupts.
    let asked = reminders()
    try await b.next(" What is the time?"); try await b.reply("Three."); await b.pass(20_000)
    #expect(reminders() == asked && t.line.owed == 0,"\(name): the next question got a reminder")
    await b.end()
}

// The reminder takes a fresh picture first. New words in that moment take its place, and there is no second reminder.
// Open point: the app counts the request as answered by then, so hands on the Mac in that moment end it with the text
// reply, without a recheck. The next question is answered as usual.
@MainActor @Test(arguments:["nothing","a touch","new words"]) func aReminderCanBeCutInItsPicture(by: String) async throws {
    let b = PolicyBench(), t = b.t, note = "This request was interrupted and sent again"
    func reminders() -> Int { t.lines.flatMap(\.messages).filter { $0.contains(note) }.count }
    try await b.start("Read the thread"); try await b.reply("It is open.")
    try await b.ask("Tell me the name of the document.",typed:true)
    let count = t.lines.count; t.line.close(); try await b.reconnected(count); await b.pass(8000)
    var held = true, waiting = false
    t.settle = { if held { waiting = true; while held { await Task.yield() } }; return true }
    let before = t.lines.map(\.creates).reduce(0,+)
    t.created("text"); t.line.emit(["type":"response.output_text.done","response_id":"text","text":"I will look."])
    t.line.emit(["type":"response.completed","response":["id":"text"]])
    try await t.until("the reminder's picture") { waiting }
    switch by {
    case "a touch": b.input(.mouseDown); await b.pass(50); b.input(.mouseUp)
    case "new words": t.line.emit(["type":"session.input_transcript.delta","delta":" And its date."])
    default: break
    }
    await b.settle(); held = false
    await b.pass(20_000)
    let asked = t.lines.map(\.creates).reduce(0,+) - before
    #expect((by == "a touch" || asked == 1 && t.line.owed == 1) && reminders() <= 1 && t.failure == nil,"\(by): \(asked) requests")
    if t.line.owed > 0 { try await b.reply("Notes, from today."); await b.pass(20_000) }
    #expect(t.line.owed == 0 && reminders() <= 1,"\(by): \(reminders()) reminders")
    let last = t.lines.map(\.creates).reduce(0,+)
    try await b.ask("What is the time?",typed:true); try await b.reply("Three."); await b.pass(20_000)
    #expect(t.lines.map(\.creates).reduce(0,+) == last + 1 && t.answers.last == "Three." && t.line.owed == 0,"\(by): the next question")
    await b.end()
}
