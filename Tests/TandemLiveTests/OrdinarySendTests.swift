import AppKit
import ClockSupport
import Testing
@testable import TandemInput
@testable import TandemCore
import TandemMemory
@testable import TandemLive
@testable import TandemSession
@testable import TandemApp

// Owner decision, December 31: every ordinary send opens one cancellable five-second card on its first
// proposal. A stop cancels that attempt alone. Nothing here knows a word, a phrase or a duration.
// Real: controller, card, loop, brain, review rules, ledger, renewal, bridge, executor.
// Faked: the panel's pixels, the transcript, the model's calls, the receiving app and macOS.
@MainActor private final class Panel: CountdownPanel {
    var canShowCountdown = true, cards = [(text:String,seconds:Int)]()
    func beginCountdown(_ label: String, seconds: Int, at point: CGPoint?) { cards.append((label,seconds)) }
    func countdown(_ seconds: Int) -> Bool { true }
    func endCountdown() {}
}

@MainActor private final class Desk {
    let w: Withdrawal, panel = Panel(), app: Controller, tap = UserInputTap()
    var t: Talk { w.t }
    var posts: Int { w.box.posts.count }
    var cards: Int { panel.cards.count }
    private var calls = 0, time = 5.0
    init(readable: Bool = true) {
        w = Withdrawal(readable:readable)
        _ = NSApplication.shared
        app = Controller(clock:w.t.clock)
        app.renderOffscreen = true
        app.offscreenCountdown = panel
        tap.executor = w.t.reviewExecutor
        app.attach(w.t.loop,executor:w.t.reviewExecutor,voice:true)
        let shown = w.t.loop.onAnswer
        w.t.loop.onAnswer = { [unowned self] in w.t.answers.append($0); shown?($0) }
    }
    func start(_ request: String = "Send Robin: Hello") async throws {
        try await w.start(source:"unused",request:request)
        t.loop.onReady?()
        t.decide = t.loop.reviewHandler(bridge:w.bridge,denyRisky:false) { [unowned self] in await app.confirm($0) }
        let run = t.dispatch
        // The session's own check after every batch, as in Loop.attempt.
        t.dispatch = { [unowned self] act,approved in
            let result = await run!(act,approved)
            try? t.loop.checkInput()
            return result
        }
    }
    func end(sourceLocation place: SourceLocation = #_sourceLocation) async {
        #expect(t.unasked.isEmpty,"nobody asked for these responses",sourceLocation:place)
        app.detach(); await t.finish()
    }
    func pass(_ ms: Int) async { for _ in 0..<(ms/50) { t.clock.advance(.milliseconds(50)); for _ in 0..<30 { await Task.yield() } } }
    func silence() async { for _ in 0..<400 where app.decision.pending { await pass(50) } }
    func open(_ name: String,pid: pid_t,to: String,body: String) { w.box.app = name; w.box.pid = pid; w.box.to = to; w.box.body = body }
    // The user's own hands.
    func input(_ kind: ObservedInput.Kind,key: UInt16? = nil) {
        time += 1
        _ = tap.route(.init(kind:kind,keyCode:key,time:time,x:key == nil ? 5 : nil,y:key == nil ? 5 : nil),filter:false)
    }
    func escape() async {
        time += 1; _ = tap.route(.init(kind:.keyDown,keyCode:53,time:time),filter:true)
        await pass(50)
        time += 1; _ = tap.route(.init(kind:.keyUp,keyCode:53,time:time),filter:true)
    }
    // One proposal of the draft on screen. True if a card opened. Without `during` the user stays silent.
    @discardableResult func send(_ how: String = "click",effect: String = "external",to: String? = nil,frame: String? = nil,declared: Object? = nil,
                                 during: (() async throws -> Void)? = nil) async throws -> Bool {
        calls += 1
        let frame = frame ?? "f_\(t.line.frames)", call = "send\(calls)", before = cards
        w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:w.screen))
        let command: Object = how == "click" ? ["do":"click","x":60,"y":30] : ["do":"key","chord":how]
        var packet: Object = ["frame_id":frame,"commands":[command]]
        packet[effect == "review explicit" ? "review" : "effect"] = effect == "review explicit" ? "explicit" : effect
        if effect == "external" {
            packet["send"] = ["kind":"message","authority":"ordinary","recipient":to ?? w.box.to,"body":w.box.body] as Object
            if let declared { packet["send"] = declared.merging(["kind":"message","authority":"ordinary"]) { own,_ in own } }
        }
        let json = String(decoding:try JSONSerialization.data(withJSONObject:packet),as:UTF8.self)
        var done = false
        let job = Task { @MainActor in defer { done = true }; try? await t.plain(call,arguments:json) }
        for _ in 0..<6000 where cards == before && !done && !app.decision.pending { await Task.yield() }
        let opened = cards > before || app.decision.pending
        if opened {
            for _ in 0..<50 { await Task.yield() }
            if let during { try await during() } else { await silence() }
        }
        for _ in 0..<60_000 where !done { await Task.yield() }
        job.cancel()
        return opened
    }
    func reply(_ text: String = "Okay.",sourceLocation place: SourceLocation = #_sourceLocation) async throws {
        let before = t.answers.count
        repeat {        // The service answers every open create. An older one can come first, and its answer is dropped.
            calls += 1
            t.created("say\(calls)")
            t.line.emit(["type":"response.output_text.done","response_id":"say\(calls)","text":text])
            t.line.emit(["type":"response.completed","response":["id":"say\(calls)"]])
            try await t.drain()
        } while t.answers.count == before && t.line.owed > 0
        #expect(t.answers.count == before + 1,"the answer was lost",sourceLocation:place)
    }
    func ask(_ words: String,typed: Bool = false) async throws {
        calls += 1
        if typed { try await t.loop.submit(words) } else { try await t.say(words); t.delegate("ask\(calls)") }
        try await t.look("ask\(calls)")
    }
    func reconnect(planned: Bool) async throws {
        let count = t.lines.count
        if planned { t.line.emit(["type":"error","error":["message":"Backend response input history is limited to 128 items."]]) }
        else {
            t.line.close()
            try await t.until("gap") { t.log.count("connection_ended") == count }
            t.clock.advance(.seconds(count))
        }
        try await t.until("connection") { t.lines.count == count + 1 }
        t.line.emit(["type":"session.started"])
        t.line.legacyActions = false
        try await t.until("first frame") { t.line.frames > 0 }
        try await t.drain()
    }
    var why: String {
        t.log.rows.filter { ["timer_refused","review_validated","duplicate_held","effect_held","review_choice","cancelled_draft_held"].contains($0["type"] as? String ?? "") }
            .suffix(5).map { row in row.map { "\($0)=\($1)" }.sorted().joined(separator:",") }.joined(separator:" ; ") + " | " + w.verdict.suffix(500)
    }
}

// A keyboard send in one app was cut off by the user's pointer and nobody knows whether
// it arrived. The connection was renewed. Then the user asked for a different message.
@MainActor @Test(arguments:["another app","same app","same app, unreadable","another app, unreadable"],
                 ["renewal","drop","no renewal"].flatMap { loss in ["click","return","cmd+return"].map { loss + ", " + $0 } })
func aSendWithAnUnknownResultNeverHoldsTheNextOne(place: String,route: String) async throws {
    let loss = route.components(separatedBy:", ")[0], how = route.components(separatedBy:", ")[1]
    let d = Desk(readable:!place.hasSuffix("unreadable")), w = d.w, t = d.t
    defer { t.loop.stop(); d.app.detach() }
    d.open("Muse",pid:1,to:"Muse",body:"First note")
    try await d.start("Send this in Muse")
    // The user clicks after the shortcut’s first key.
    w.box.onCommand = { d.input(.mouseDown); d.input(.mouseUp) }
    #expect(try await d.send("cmd+return"),"\(d.why)")
    #expect(t.loop.paused && t.loop.ledger.entries.last?.statuses == ["interrupted"],"\(t.loop.ledger.entries)")
    await d.pass(3000)
    #expect(!t.loop.paused)
    try await t.look("resumed")
    try await d.reply("I can’t tell whether that arrived.")
    if loss != "no renewal" { try await d.reconnect(planned:loss == "renewal") }
    let before = d.cards, posted = d.posts
    if place.hasPrefix("another app") { d.open("Claude",pid:2,to:"Claude",body:"Second note") } else { w.box.body = "Second note" }
    try await d.ask("Ask Claude about the second note")
    #expect(try await d.send(how),"\(d.why)")
    #expect(d.cards == before + 1 && d.panel.cards.last?.seconds == 5 && d.posts == posted + 1,"\(d.why)")
    // Another message is not a second copy.
    #expect(d.panel.cards.last?.text.contains("already posted") == false && d.panel.cards.last?.text.contains("Tab") == false)
    // One press for each card. The same message again opens another card that says so.
    try await t.look("after")
    #expect(d.posts == posted + 1)
    #expect(try await d.send(how) { await d.pass(1000); d.app.bubble.choose(false) })
    #expect(d.posts == posted + 1 && d.panel.cards.last?.text.contains("already posted") == true)
    await d.end()
}

// The user asks for the same message again. The card opens at once and says that it was already posted.
@MainActor @Test(arguments:["renewal","drop"],["click","cmd+return"]) func theSameMessageAgainWarnsAndCountsDown(loss: String,how: String) async throws {
    let d = Desk(), w = d.w, t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    w.box.onCommand = { d.input(.mouseDown); d.input(.mouseUp) }
    #expect(try await d.send("cmd+return"))
    await d.pass(3000); try await t.look("resumed"); try await d.reply()
    try await d.reconnect(planned:loss == "renewal")
    try await d.ask("Send it again")
    #expect(try await d.send(how),"\(d.why)")
    #expect(d.panel.cards.last?.text.contains("already posted at") == true && d.panel.cards.last?.seconds == 5 && d.posts == 1,"\(d.why)")
    await d.end()
}

private let twice = "may arrive twice", posted = "already posted at"

extension Desk {
    // The first send, and how what came of it got lost or was confirmed.
    fileprivate func first(_ how: String,_ key: String,declared: Object? = nil) async throws {
        let run = t.dispatch, before = posts
        switch how {
        case "drop before the result": t.dispatch = { [unowned self] act,approved in let result = await run!(act,approved); t.line.close(); return result }
        case "no result":
            t.dispatch = { [unowned self] act,approved in
                _ = t.loop.guardEffect(act,approved:approved)
                _ = await w.bridge.run(act,ticket:t.reviewExecutor.generation,confirmed:approved)
                t.line.close()
                try? await Task.sleep(for:.seconds(600))      // Cancelled with the connection.
                return BatchResult([.interrupted])
            }
        case "cut off": w.box.onCommand = { self.input(.mouseDown); self.input(.mouseUp) }
        default: break
        }
        #expect(try await send(key,declared:declared),"\(why)")
        #expect(posts == before + (how == "cut off" ? 0 : 1),"\(why)")      // Command went down. Return never followed.
        t.dispatch = run
        switch how {
        case "cut off": await pass(3000); try await t.look("resumed"); try await reply("I can’t tell whether that arrived.")
        case "drop before the result","no result":
            let count = t.lines.count
            try await t.until("gap") { t.log.count("connection_ended") == count }
            t.clock.advance(.seconds(count))
            try await t.until("connection") { t.lines.count == count + 1 }
            t.line.emit(["type":"session.started"]); t.line.legacyActions = false
            try await t.until("first frame") { t.line.frames > 0 }
            try await t.drain(); await pass(500)
        default: break
        }
    }
    fileprivate func hide(_ draft: String) {
        w.box.hidden = draft != "readable"
        if draft == "nothing readable" { w.box.focus = ("AXGroup","","Compose") }
    }
}

// Spec 1.9. The press went out and nobody knows whether the message arrived. The next proposal gets one ordinary
// five-second card, which says that the message may arrive twice, also when this Mac can read neither text nor recipient.
@MainActor @Test(arguments:["drop before the result","no result","cut off"],
                 ["readable","text unreadable","nothing readable"].flatMap { draft in ["same","text left out","nothing named"].map { draft + ", " + $0 } })
func aNewAttemptAfterAnUncertainSendWarns(how: String,draft: String) async throws {
    let part = draft.components(separatedBy:", ")
    for answered in [false,true] {        // An answer after the loss confirms nothing.
        let d = Desk(), t = d.t
        defer { t.loop.stop(); d.app.detach() }
        try await d.start()
        try await d.first(how,"cmd+return")
        if answered, how != "cut off" { try await d.reply("I can’t tell whether that arrived.") }
        d.hide(part[0])
        let cards = d.cards, went = d.posts, creates = t.line.creates
        try await d.ask("Send it")
        let declared: Object = part[1] == "same" ? ["recipient":"Robin","body":d.w.box.body] : part[1] == "text left out" ? ["recipient":"Robin"] : [:]
        #expect(try await d.send("cmd+return",declared:declared),"\(d.why)")
        let card = d.panel.cards.last
        #expect(card?.text.contains(twice) == true && card?.seconds == 5,"\(card?.text ?? "") \(d.why)")
        #expect(card?.text.contains(posted) == (part[0] == "readable" || part[1] == "same"),"\(card?.text ?? "")")
        #expect(d.cards == cards + 1 && d.posts == went + 1 && t.line.creates > creates,"\(d.cards) cards, \(d.posts) sent. \(d.why)")
        #expect(d.w.verdict.contains(twice),"\(d.w.verdict.suffix(400))")       // The model is told what the card said.
        #expect(t.log.rows.filter { $0["type"] as? String == "review_choice" }.allSatisfy { $0["timed"] as? Bool == true })
        await d.end()
    }
}

// Where nothing is uncertain the card says nothing of the kind.
@MainActor @Test(arguments:["first send","stopped","never pressed","another recipient","another text","another recipient, text left out",
                            "confirmed","confirmed, then a drop","answered aloud, then a drop"],["readable","text unreadable","nothing readable"])
func aCardWarnsOnlyWhereDeliveryIsUncertain(before: String,draft: String) async throws {
    let d = Desk(), t = d.t, w = d.w
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    var went = 1, declared: Object?
    switch before {
    case "first send": went = 0
    case "stopped":
        #expect(try await d.send("cmd+return") { await d.pass(1000); d.app.bubble.choose(false) })
        went = 0; try await d.reply("Not sent."); try await d.reconnect(planned:false); await d.pass(500)
    case "never pressed":       // The user's hands come after the countdown and before the press.
        w.beforePress = { d.input(.mouseDown); d.input(.mouseUp) }
        #expect(try await d.send("cmd+return"))
        went = 0; await d.pass(3000); try await t.look("resumed"); try await d.reply("It did not go out.")
        try await d.reconnect(planned:false); await d.pass(500)
    case "another recipient": try await d.first("drop before the result","cmd+return"); w.box.to = "Sam"; w.box.body = "Lunch?"
    case "another text": try await d.first("drop before the result","cmd+return"); w.box.body = "Lunch?"
    case "another recipient, text left out":
        try await d.first("drop before the result","cmd+return"); w.box.to = "Sam"; w.box.body = "Lunch?"; declared = ["recipient":"Sam"]
    case "answered aloud, then a drop":
        try await d.reply("Ready."); try await d.ask("Send it")
        try await d.first("","cmd+return"); try await d.reply("Sent."); try await d.reconnect(planned:false); await d.pass(500)
    default:
        try await d.first("","cmd+return"); try await t.look("seen"); try await d.reply("Sent.")
        if before.hasSuffix("drop") { try await d.reconnect(planned:false); await d.pass(500) }
    }
    #expect(d.posts == went,"\(d.why)")
    d.hide(draft)
    try await d.ask("Send it")
    let cards = d.cards
    #expect(try await d.send("cmd+return",declared:declared),"\(d.why)")
    let card = d.panel.cards.last
    #expect(card?.text.contains(twice) == false && card?.seconds == 5,"\(card?.text ?? "")")
    // A confirmed send of the same message keeps its own sentence, and the repeat is one card and one more message.
    let same = before.hasPrefix("confirmed") || before.hasPrefix("answered")
    #expect(card?.text.contains(posted) == same,"\(card?.text ?? "")")
    #expect(d.cards == cards + 1 && d.posts == went + 1,"\(d.why)")
    await d.end()
}

// One earlier send of this message is confirmed, and another one could be the same and is not. The card says both, the
// uncertain one first, whichever of them was last.
@MainActor @Test(arguments:["confirmed, uncertain","uncertain, confirmed"],["drop before the result","no result"])
func aConfirmedSendDoesNotHideAnUncertainOne(order: String,how: String) async throws {
    let d = Desk(), t = d.t, w = d.w
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    for part in order.components(separatedBy:", ") {
        if part == "confirmed" {
            (w.box.hidden,w.box.focus,w.box.body) = (false,nil,"Hello")
            try await d.first("","cmd+return"); try await t.look("seen"); try await d.reply("Sent.")
        } else {        // Nothing of this one can be read, and the model named nothing.
            w.box.body = "Lunch?"; d.hide("nothing readable")
            try await d.first(how,"cmd+return",declared:[:])
        }
        try await d.ask("And the next one")
    }
    (w.box.hidden,w.box.focus,w.box.body) = (false,nil,"Hello")
    let cards = d.cards
    #expect(try await d.send("cmd+return"),"\(d.why)")
    let card = d.panel.cards.last?.text ?? "", doubt = card.range(of:twice)?.lowerBound, fact = card.range(of:posted)?.lowerBound
    #expect(doubt != nil && fact != nil && doubt! < fact! && card.components(separatedBy:twice).count == 2,"\(card)")
    #expect(d.panel.cards.last?.seconds == 5 && d.cards == cards + 1 && d.posts == 3 && d.w.verdict.contains(twice),"\(d.why)")
    await d.end()
}

// Spec 5.1 with 1.9. One act can click into the field, type and send. It is the same send as a press alone, before the
// loss and after it. An act that ended in the text never sent, and leaves no warning.
@MainActor @Test(arguments:["grouped, grouped","grouped, alone","alone, grouped"],
                 ["lost","hands at Return","hands in the text","clean","clean, then a drop","another text","another recipient"])
func aGroupedSendWarnsLikeAPressAlone(shapes: String,before: String) async throws {
    let b = PolicyBench(), w = b.world, shape = shapes.components(separatedBy:", ")
    defer { b.t.loop.stop(); b.app.detach() }
    func send(_ shape: String,_ text: String = "Hello",to name: String = "Robin") async throws -> Bool {
        w.body = shape == "alone" ? text : ""
        let enter: Object = ["do":"key","chord":"return"]
        return try await b.act(shape == "alone" ? [enter] : [PolicyBench.click(.field),["do":"type","text":text],enter],effect:"external",
                               send:["kind":"message","authority":"ordinary","recipient":name,"body":text])
    }
    try await b.start(); try await b.look()
    let hands = { b.input(.mouseDown); b.input(.mouseUp) }
    if before == "hands in the text" { w.onText = { w.onText = nil; hands() } }
    if before == "hands at Return" { w.onReturn = hands }
    b.loseResult = ["lost","another text","another recipient"].contains(before)
    let lost = b.loseResult, count = b.t.lines.count
    #expect(try await send(shape[0]),"\(b.why())")
    let stopped = before == "hands in the text" && shape[0] == "grouped"
    #expect(b.posts == (stopped ? 0 : 1),"\(b.why())")
    if before.hasPrefix("hands") { await b.pass(3000); try await b.look(); try await b.reply("I will look.") }
    if before.hasPrefix("clean") { try await b.look(); try await b.reply("Sent.") }
    if before.hasSuffix("drop") { b.t.line.close() }
    if lost || before.hasSuffix("drop") { try await b.reconnected(count); await b.pass(500) }
    w.onText = nil; w.readable = false
    try await b.ask(" Send it."); try await b.look()
    let cards = b.cards, posts = b.posts
    #expect(try await send(shape[1],before == "another text" ? "Lunch?" : "Hello",to:before == "another recipient" ? "Sam" : "Robin"),"\(b.why())")
    let card = b.panel.cards.last
    #expect(card?.text.contains(twice) == ["lost","hands at Return"].contains(before) && card?.seconds == 5,"\(card?.text ?? "") \(b.why())")
    #expect(card?.text.contains(posted) == !(stopped || before.hasPrefix("another")),"\(card?.text ?? "")")
    #expect(b.cards == cards + 1 && b.posts == posts + 1,"\(b.why())")
    await b.end()
}

// A press counts as a send whether the model declared it or the button's own name opened the card, alone
// or in a group, and the press that ran counts, whatever stands behind it.
private enum Way: String, CaseIterable {
    case declared, fallback = "a listed button", grouped = "a listed button, grouped", opened = "a listed button behind open_app"
    // Declared external, with no word of a message.
    case outward = "external", outwardFirst = "external, text and Return behind", outwardLast = "external, field and text before"
    case outwardReturn = "external, field, text and Return", outwardDraft = "external, field and Return"
    case outwardEnter = "external, Return behind"
}
extension PolicyBench {
    fileprivate func send(_ way: Way,named name: String = "Send") async throws -> Bool {
        let press = Self.click(.send)
        world.sendName = way == .declared ? "Send" : name
        return switch way {
        case .declared: try await act([["do":"key","chord":"return"]],effect:"external",send:["kind":"message","authority":"ordinary","recipient":world.place.to] as Object)
        case .fallback: try await act([press])
        case .grouped: try await act([Self.click(.field),["do":"type","text":"!"],press])
        case .outward: try await act([press],effect:"external")
        case .outwardFirst: try await act([press,["do":"type","text":" More"],["do":"key","chord":"return"]],effect:"external")
        case .outwardReturn: try await act([Self.click(.field),["do":"type","text":"!"],["do":"key","chord":"return"]],effect:"external")
        case .outwardDraft: try await act([Self.click(.field),["do":"key","chord":"return"]],effect:"external")
        case .outwardEnter: try await act([press,["do":"key","chord":"return"]],effect:"external")
        case .outwardLast: try await act([Self.click(.field),["do":"type","text":"!"],press],effect:"external")
        case .opened: try await act([["do":"open_app","name":"Claude"],press])
        }
    }
    // The next card after one send. `lost`: its result never arrives.
    fileprivate func next(after first: () async throws -> Bool,lost: Bool,then second: () async throws -> Bool) async throws -> String {
        let count = t.lines.count
        loseResult = lost
        #expect(try await first(),"\(why())")
        #expect(posts == 1 && cards == 1,"\(why())")
        if !lost { try await look(); try await reply("Sent."); t.line.close() }
        try await reconnected(count); await pass(500)
        world.readable = false
        try await ask(" Go on."); try await look()
        #expect(try await second(),"\(why())")
        #expect(posts == 2 && cards == 2 && panel.cards.last?.seconds == 5,"\(why())")
        return panel.cards.last?.text ?? ""
    }
}

@MainActor @Test(arguments:Way.allCases.flatMap { a in [Way.declared,.fallback,.grouped,.outwardFirst,.outwardLast,.outwardReturn,.outwardDraft].map { [a.rawValue,$0.rawValue] } },[true,false])
func everyWayToSendLeavesAndShowsTheWarning(ways: [String],lost: Bool) async throws {
    let b = PolicyBench(), way = ways.compactMap(Way.init)
    defer { b.t.loop.stop(); b.app.detach() }
    try await b.start(); try await b.look()
    b.world.drafts = ["Muse":"Hello","Claude":"Hello"]
    let card = try await b.next(after:{ try await b.send(way[0]) },lost:lost,then:{ try await b.send(way[1]) })
    #expect(card.contains(twice) == lost,"\(card)")
    #expect(b.told(twice) == lost)
    await b.end()
}

@MainActor @Test(arguments:["Post","Submit","Reply all","Send now","发布"],["lost","confirmed","external, lost","external, confirmed"])
func aPressOnAListedButtonCountsAsASend(name: String,how: String) async throws {
    let way = how.hasPrefix("external") ? Way.outward : .fallback, lost = how.hasSuffix("lost")
    let b = PolicyBench()
    defer { b.t.loop.stop(); b.app.detach() }
    try await b.start(); try await b.look()
    b.world.body = "Hello"
    let card = try await b.next(after:{ try await b.send(way,named:name) },lost:lost,then:{ try await b.send(way,named:name) })
    #expect(card.contains(twice) == lost,"\(card)")
    await b.end()
}

@MainActor @Test(arguments:["Send, Return","Send, text, Return","Return, Send"],["declared, lost","declared","by its name, lost","by its name","external, lost","external"])
func thePressThatRanCounts(shape: String,how: String) async throws {
    let declared = how.hasPrefix("declared"), lost = how.hasSuffix("lost")
    let b = PolicyBench(), press = PolicyBench.click(.send), enter: Object = ["do":"key","chord":"return"], more: Object = ["do":"type","text":" More"]
    defer { b.t.loop.stop(); b.app.detach() }
    try await b.start(); try await b.look()
    b.world.body = "Hello"
    let commands = shape == "Send, Return" ? [press,enter] : shape == "Return, Send" ? [enter,press] : [press,more,enter]
    let message: Object = ["kind":"message","authority":"ordinary","recipient":"Robin"]
    let card = try await b.next(after:{ try await b.act(commands,effect:how.hasPrefix("by") ? "none" : "external",send:declared ? message : nil) },
                                lost:lost,then:{ try await b.send(.declared) })
    #expect(b.world.posts.first == ["Muse","Robin","Hello"],"\(b.world.posts)")
    // Whether a Return sent is unknown when the click on the button behind it was left out.
    #expect(card.contains(twice) == (lost || shape == "Return, Send"),"\(card)")
    await b.end()
}

// In a mail the Return only starts a new line. It uses up the card's one press, and the click on Send behind it stays
// out. This Mac cannot tell whether the Return sent, so the next card says that the message may arrive twice, and the
// model reads which press ran. A press with no other one left out behind it stays a confirmed send.
@MainActor @Test(arguments:["text, Return, Send","Return, Send","Return, Send, by its name","field, text, Return","Return, wait","Send, another click"],
                 [true,false])
func aPressLeftOutBehindAnotherLeavesADoubt(shape: String,drop: Bool) async throws {
    let b = PolicyBench(), w = b.world, enter: Object = ["do":"key","chord":"return"], send = PolicyBench.click(.send)
    defer { b.t.loop.stop(); b.app.detach() }
    func text(_ value: String) -> Object { ["do":"type","text":value] }
    let named = ["Return, Send, by its name","Send, another click"].contains(shape), unsure = shape.hasPrefix("text") || shape.hasPrefix("Return, Send")
    let commands: [Object] = switch shape {
    case "text, Return, Send": [text("Hi"),enter,send]
    case "field, text, Return": [PolicyBench.click(.field),text("Hi"),enter]
    case "Return, wait": [enter,["do":"wait","ms":100]]
    case "Send, another click": [send,PolicyBench.click(.other)]
    default: [enter,send]
    }
    try await b.start(); try await b.look()
    w.newLine = unsure
    w.body = commands.contains { $0["do"] as? String == "type" } ? "" : "Hi"
    let message: Object = ["kind":"message","authority":"ordinary","recipient":"Robin","body":"Hi"], count = b.t.lines.count
    #expect(try await b.act(commands,effect:named ? "none" : "external",send:named ? nil : message),"\(b.why())")
    #expect(b.cards == 1 && b.posts == (unsure ? 0 : 1) && w.touched.contains(.send) == shape.hasPrefix("Send"),"\(b.why())")
    #expect(b.told("The Return on the card ran. The click behind it did not run.") == unsure,"\(b.why())")
    try await b.look(); try await b.reply("I will look.")
    if drop { b.t.line.close(); try await b.reconnected(count); await b.pass(500) }
    w.readable = false
    try await b.ask(" Go on."); try await b.look()
    #expect(try await b.act([send],effect:"external",send:message),"\(b.why())")
    let card = b.panel.cards.last
    #expect(b.cards == 2 && card?.seconds == 5 && b.posts == (unsure ? 1 : 2),"\(b.why())")
    #expect(card?.text.contains(twice) == unsure,"\(card?.text ?? "")")
    await b.end()
}

// An act holds three commands, so a send often comes in two: the app, the field and the text, then the Return. The first
// one is declared as a send too and presses nothing. It leaves no record, and the card of the Return says nothing of it.
@MainActor @Test(arguments:["open, field, text","field, text","unnamed field, text"],["readable","unreadable","readable, lost","unreadable, lost"])
func aSendWithoutAPressLeavesNoRecord(shape: String,draft: String) async throws {
    let b = PolicyBench(), w = b.world, enter: Object = ["do":"key","chord":"return"], lost = draft.hasSuffix("lost")
    defer { b.t.loop.stop(); b.app.detach() }
    let message: Object = ["kind":"message","authority":"ordinary","recipient":"Robin","body":"Hello"]
    let way: [Object] = (shape.hasPrefix("open") ? [["do":"open_app","name":"Claude"]] : []) + [PolicyBench.click(.field),["do":"type","text":"Hello"]]
    try await b.start(); try await b.look()
    w.readable = draft.hasPrefix("readable"); w.exposed = !shape.hasPrefix("unnamed")
    b.loseResult = lost
    let count = b.t.lines.count
    #expect(try await b.act(way,effect:"external",send:message),"\(b.why())")
    #expect(b.posts == 0 && w.body == "Hello","\(b.why())")
    if lost { try await b.reconnected(count); await b.pass(500) }
    for (round,sent) in [false,true].enumerated() {
        if sent { try await b.reply("Sent."); try await b.ask(" Again.") }
        try await b.look()
        #expect(try await b.act([enter],effect:"external",send:message),"\(b.why())")
        let card = b.panel.cards.last?.text ?? ""
        #expect(b.posts == round + 1 && !card.contains(twice) && card.contains(posted) == sent,"\(card) \(b.why())")
    }
    await b.end()
}

// A button that deletes or pays has its card for its name and sends no message. Nothing later warns because of it.
@MainActor @Test(arguments:["Delete","Pay","Purchase now","删除","支付"],["a listed button","a listed button, grouped","external","external, text and Return behind","external, field and text before","external, Return behind"])
func aDeletionOrPaymentIsNoSend(name: String,way: String) async throws {
    let b = PolicyBench()
    defer { b.t.loop.stop(); b.app.detach() }
    try await b.start(); try await b.look()
    b.world.body = "Hello"
    let card = try await b.next(after:{ try await b.send(#require(Way(rawValue:way)),named:name) },lost:true,then:{ try await b.send(.declared) })
    #expect(!card.contains(twice) && !card.contains(posted),"\(card)")
    await b.end()
}

// A click on another button uses up the card, and the Return behind it stays out. Nothing was sent.
@MainActor @Test(arguments:["Allow","Open"]) func aReturnLeftOutBehindAnotherButtonIsNoSend(name: String) async throws {
    let b = PolicyBench()
    defer { b.t.loop.stop(); b.app.detach() }
    try await b.start(); try await b.look()
    b.world.body = "Hello"
    let card = try await b.next(after:{ try await b.send(.outwardEnter,named:name) },lost:true,then:{ try await b.send(.declared) })
    #expect(!card.contains(twice) && !card.contains(posted) && b.world.keys == [36],"\(card) \(b.world.keys)")
    await b.end()
}

// The point can lie on an icon with a name of its own. The button around it takes the click, and its name decides.
@MainActor @Test(arguments:[("Delete comment",false),("Pay",false),("Add comment",true)],["a listed button","a listed button, grouped","external","external, field and text before"])
func theButtonAroundAnIconDecides(button: (name: String,sends: Bool),way: String) async throws {
    let b = PolicyBench()
    defer { b.t.loop.stop(); b.app.detach() }
    try await b.start(); try await b.look()
    b.world.body = "Hello"; b.world.around = button.name
    let card = try await b.next(after:{ try await b.send(#require(Way(rawValue:way)),named:"comment") },lost:true,then:{ try await b.send(.declared) })
    #expect(card.contains(twice) == button.sends,"\(card)")
    await b.end()
}

// Text and a Return are a search as well. The model calls that none, and it has no card and no record. A payment or a
// deletion has its own question and is no send either.
@MainActor @Test(arguments:["none","payment","deletion"],[true,false])
func textAndReturnOfAnotherKindIsNoSend(effect: String,lost: Bool) async throws {
    let b = PolicyBench(), asks = effect != "none"
    defer { b.t.loop.stop(); b.app.detach() }
    try await b.start(); try await b.look()
    let count = b.t.lines.count
    b.loseResult = lost
    let asked = try await b.act([PolicyBench.click(.field),["do":"type","text":"Hello"],["do":"key","chord":"return"]],effect:effect) {
        if asks { b.app.bubble.answer(true) }
    }
    #expect(asked == asks && b.posts == 1 && b.cards == 0,"\(b.why())")
    if lost { try await b.reconnected(count); await b.pass(500) } else { try await b.look(); try await b.reply("Done.") }
    b.world.readable = false
    try await b.ask(" Send it."); try await b.look()
    #expect(try await b.send(.outwardReturn) && b.cards == 1,"\(b.why())")
    let card = b.panel.cards.last?.text ?? ""
    #expect(!card.contains(twice) && !card.contains(posted),"\(card)")
    await b.end()
}

// The first send is uncertain, the second one of the same message is confirmed. That settles this message.
@MainActor @Test(arguments:[true,false]) func aConfirmedRepeatSettlesTheMessage(drop: Bool) async throws {
    let b = PolicyBench()
    defer { b.t.loop.stop(); b.app.detach() }
    let message: Object = ["kind":"message","authority":"ordinary","recipient":"Robin","body":"Hello"]
    let send = { try await b.act([["do":"key","chord":"return"]],effect:"external",send:message) }
    try await b.start(); try await b.look()
    b.world.body = "Hello"
    let second = try await b.next(after:send,lost:true,then:send)
    #expect(second.contains(twice),"\(second)")
    try await b.look(); try await b.reply("Sent.")
    let count = b.t.lines.count
    if drop { b.t.line.close(); try await b.reconnected(count); await b.pass(500) }
    try await b.ask(" Once more."); try await b.look()
    #expect(try await send(),"\(b.why())")
    let card = b.panel.cards.last?.text ?? ""
    #expect(b.posts == 3 && card.contains(posted) && !card.contains(twice),"\(card)")
    await b.end()
}

// The same words went to two places: lost, confirmed, and now a third card. The confirmed one settles only what went to
// its own recipient. An unknown recipient is nobody's.
@MainActor @Test(arguments:[("Robin, Sam, unknown",true),("Robin, unknown, Robin",true),("Robin, unknown, unknown",true),("unknown, Robin, Robin",true),
                            ("Robin, Robin, unknown",false),("Robin, Robin, Robin",false),("Robin, Sam, Sam",false)])
func aConfirmedSendSettlesOnlyItsOwnRecipient(order: String,doubt: Bool) async throws {
    let b = PolicyBench(), names = order.components(separatedBy:", ").map { $0 == "unknown" ? "" : $0 }
    defer { b.t.loop.stop(); b.app.detach() }
    func send(_ round: Int) async throws -> Bool {
        try await b.act([["do":"key","chord":"return"]],effect:"external",
                        send:["kind":"message","authority":"ordinary","recipient":names[round],"body":"Hello"])
    }
    try await b.start(); try await b.look()
    b.world.body = "Hello"; b.world.readable = names[0] == "Robin"
    _ = try await b.next(after:{ try await send(0) },lost:true,then:{ try await send(1) })
    try await b.look(); try await b.reply("Sent.")
    try await b.ask(" Once more."); try await b.look()
    #expect(try await send(2),"\(b.why())")
    let card = b.panel.cards.last?.text ?? ""
    #expect(b.posts == 3 && card.contains(posted) && card.contains(twice) == doubt,"\(card)")
    await b.end()
}

// A click on something that is no field uses up the card's one press, so the Return behind it never runs. Nothing was
// sent, and the next card says nothing of an earlier send.
@MainActor @Test(arguments:[true,false]) func aSkippedReturnLeavesNoWarning(drop: Bool) async throws {
    let b = PolicyBench(), w = b.world
    defer { b.t.loop.stop(); b.app.detach() }
    let enter: Object = ["do":"key","chord":"return"], send: Object = ["kind":"message","authority":"ordinary","recipient":"Robin","body":"Hello"]
    try await b.start(); try await b.look()
    w.body = "Hello"; b.loseResult = drop
    let count = b.t.lines.count
    #expect(try await b.act([PolicyBench.click(.other),enter],effect:"external",send:send),"\(b.why())")
    #expect(b.posts == 0 && w.touched == [.other],"\(b.why())")
    if drop { try await b.reconnected(count); await b.pass(500) }
    w.readable = false
    try await b.ask(" Send it."); try await b.look()
    #expect(try await b.act([enter],effect:"external",send:send),"\(b.why())")
    let card = b.panel.cards.last?.text ?? ""
    #expect(!card.contains(twice) && !card.contains(posted) && b.posts == 1,"\(card) \(b.why())")
    await b.end()
}

// A stop cancels one attempt. Once the model has what the user said, its next proposal opens a fresh card.
@MainActor @Test(arguments:["voice stop","voice in one breath","button stop","escape","no","typed","keys","pointer","sound"],
                 ["click readable","return readable","click unreadable","return unreadable"])
func aStopCancelsOneAttempt(stop: String,place: String) async throws {
    let how = place.components(separatedBy:" ")[0], draft = place.components(separatedBy:" ")[1]
    let d = Desk(readable:draft == "readable"), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    #expect(try await d.send(how) {
        await d.pass(1100)
        switch stop {
        case "voice stop": try await d.voiceStop("Stop.")
        case "voice in one breath": try await d.voiceStop("Stop. Send it now")
        case "button stop": d.app.stop(control:.menu)
        case "escape": await d.escape()
        case "no": d.app.bubble.choose(false)
        case "typed": try await t.loop.steer("Stop. Send it now")
        case "keys": d.input(.keyDown,key:0); d.input(.keyUp,key:0); try? t.loop.checkInput()
        case "pointer": d.input(.mouseDown); d.input(.mouseUp); try? t.loop.checkInput()
        case "sound": t.line.emit(["type":"input_audio_buffer.speech_started","event_id":"one"]); try await t.drain(); await d.silence()
        default: break
        }
    },"\(d.why)")
    // A sound without words stops nothing. Its card sends, and the next one is a second message.
    let sent = stop == "sound" ? 1 : 0
    #expect(d.posts == sent && d.cards == 1)
    switch stop {
    case "voice stop": try await d.reply("Stopped."); try await d.ask("Send it now")
    case "voice in one breath": try await t.look("both")      // The model has the whole sentence and goes on.
    case "button stop": try await d.ask("Send it now")
    case "escape","no": try await d.reply("Not sent."); try await d.ask("Send it now")
    case "typed": try await t.look("typed")
    case "keys","pointer": await d.pass(7000); #expect(!t.loop.paused); try await t.look("resumed")
    default: try await t.look("quiet")      // The sound never became words. Nothing is owed to anyone.
    }
    #expect(try await d.send(how),"\(d.why)")
    #expect(d.cards == 2 && d.panel.cards.last?.seconds == 5 && d.posts == sent + 1 && d.app.busy,"\(d.why)")
    #expect(d.panel.cards.last?.text.contains("Tab") == false)
    try await t.look("after")
    #expect(d.posts == sent + 1)
    await d.end()
}

// Controls. Live opened a response for the user's words. What the response before it still proposes opens
// nothing, in front of a card or after one.
@MainActor @Test(arguments:["first card","after a stop"],["click","return"]) func anOldProposalOpensNothing(when: String,how: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    if when == "after a stop" {
        #expect(try await d.send(how) { await d.pass(1000); try await d.voiceStop("Stop.") })
        try await t.look("w")
    }
    let cards = d.cards, frame = "f_\(t.line.frames)"
    d.w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:d.w.screen))
    t.created("old"); try await t.drain()
    try await t.say(" No, wait"); t.delegate("newer"); t.created("newer"); try await t.drain()
    let command: Object = how == "click" ? ["do":"click","x":60,"y":30] : ["do":"key","chord":how]
    let packet: Object = ["frame_id":frame,"commands":[command],"effect":"external",
                          "send":["kind":"message","authority":"ordinary","recipient":"Robin","body":"Hello"] as Object]
    t.line.emit(["type":"response.output_item.done","response_id":"old","item":["type":"function_call","name":"act","call_id":"oldcall",
        "arguments":String(decoding:try JSONSerialization.data(withJSONObject:packet),as:UTF8.self)]])
    t.line.emit(["type":"response.completed","response":["id":"old"]])
    try await t.drain(); await d.pass(6000)
    #expect(d.output("oldcall")?["reason"] as? String == "stale_response","\(d.output("oldcall") ?? [:])")
    #expect(d.cards == cards && d.posts == 0,"\(d.why)")
    await d.end()
}

// A stop during the fresh card posts nothing, however often it happens.
@MainActor @Test(arguments:["click","return"]) func everyFreshCardCanBeStopped(how: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    for n in 1...3 {
        #expect(try await d.send(how) { await d.pass(1000); try await d.voiceStop("Stop \(n).","w\(n)") },"\(d.why)")
        #expect(d.cards == n && d.posts == 0)
        try await d.reply("Stopped."); try await d.ask("Send it now")
    }
    #expect(try await d.send(how))
    #expect(d.cards == 4 && d.posts == 1)
    await d.end()
}

// The model declares a payment or a deletion, by its effect alone or by review explicit alone.
// Both wait for Yes, also after a stop and a renewal. Silence never presses.
@MainActor @Test(arguments:["payment","deletion","review explicit"],[false,true]) func consequentialActionsStillNeedYes(declared: String,yes: Bool) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    #expect(try await d.send { await d.pass(1000); try await d.voiceStop("Stop.") })
    #expect(d.posts == 0 && d.cards == 1)
    try await d.reply("Stopped.")
    try await d.reconnect(planned:true)
    if declared == "review explicit" { t.line.legacyActions = true }
    try await d.ask("Do the other thing")
    // The five-second card never opens for these: only the Yes/No does.
    let timers = d.cards
    let shown = try await d.send(effect:declared) {
        #expect(!t.loop.timedReview)
        await d.pass(6000)
        #expect(d.app.decision.pending && d.posts == 0)
        d.app.bubble.choose(yes)
        await d.pass(50)
    }
    #expect(shown && d.cards == timers && d.posts == (yes ? 1 : 0),"\(d.why)")
    #expect(t.lines.count == 2 && t.loop.reviewSource == "button")      // The Yes/No card opened and the button answered it.
    await d.end()
}

// Another app comes to the front by itself under the card: the send still goes out once. With another
// display layout than the picture's nothing goes out.
@MainActor @Test(arguments:["app","display"],["click","return"]) func onlyAChangedDisplayStopsTheSend(change: String,how: String) async throws {
    let d = Desk(), w = d.w, t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    #expect(try await d.send(how) { await d.pass(1000); d.app.bubble.choose(false) })
    try await d.reply("Stopped."); try await d.ask("Send it now")
    #expect(d.posts == 0)
    #expect(try await d.send(how) {
        await d.pass(1000)
        if change == "app" { w.box.pid = 9 }
        else {
            var other = w.screen
            other.scale = 2
            w.bridge.record(FrameRecord(id:"f_\(t.line.frames)",mapping:Mapping(shotW:100,shotH:100,display:w.screen),layout:[other]))
        }
        await d.silence()
    })
    #expect(d.posts == (change == "app" ? 1 : 0),"\(d.why)")
    await d.end()
}

// The To field on the screen can name someone else than the packet does. The card opens, shows the
// name on the screen, and the model is told what the card showed.
@MainActor @Test(arguments:["fits","names someone else"]) func theToFieldMustFitTheRequest(name: String) async throws {
    let d = Desk(), w = d.w, t = d.t
    defer { t.loop.stop(); d.app.detach() }
    w.box.anonymous = true; w.box.unpaired = true
    let field = AXUIElementCreateApplication(900_100), box = w.box
    w.bridge.readForm = { (.init(field:field,shown:box.to),box.body) }
    try await d.start()
    let opened = try await d.send(to:name == "fits" ? "Robin" : "Rae")
    #expect(opened && d.posts == 1,"\(d.why)")
    #expect(d.panel.cards.last?.text.contains("Send to Robin") == true && w.verdict.contains("Send to Robin"),"\(d.why)")
    await d.end()
}

// One request: a card is stopped, the next card is approved and posts, the user adds words and the
// connection goes. The newest event counts. The new connection gets the words and both facts in order.
@MainActor @Test(arguments:["drop","renewal"],["words before, countdown","words before, tab","words in the gap, countdown","words in the gap, tab"])
func aLaterApprovalEndsTheStop(loss: String,route: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    #expect(try await d.send { await d.pass(1000); d.app.bubble.choose(false) })
    #expect(d.posts == 0 && t.loop.denialStanding)
    try await t.look("corrected")
    d.w.box.body = "Hello again"
    #expect(try await d.send { if route.hasSuffix("tab") { d.app.decision.resolve(true,source:.tab) } else { await d.silence() } })
    #expect(d.posts == 1 && !t.loop.denialStanding && !t.brain.refusedCurrent,"\(d.why)")
    let words = "Then open the calendar", gap = route.hasPrefix("words in the gap")
    // Typed words wait for a frame that never comes on the old connection.
    var held = gap
    t.settle = { try await t.until("release") { !held }; return true }
    var typed: Task<Void,Never>?
    if gap { typed = Task { @MainActor in _ = try? await t.loop.submit(words) }; try await t.drain() } else { try await t.say(words) }
    let count = t.lines.count
    if loss == "renewal" { t.line.emit(["type":"error","error":["message":"Backend response input history is limited to 128 items."]]) }
    else { t.line.close() }
    try await t.until("gap") { t.log.count("connection_ended") == count }
    held = false
    if loss == "drop" { t.clock.advance(.seconds(count)) }
    try await t.until("connection") { t.lines.count == count + 1 }
    t.line.emit(["type":"session.started"])
    try await t.drain(); await d.pass(6000); try await t.drain()
    await typed?.value
    let seed = t.seeds.last?.joined(separator:"\n") ?? ""
    let told = String(decoding:try JSONSerialization.data(withJSONObject:t.line.sent),as:UTF8.self)
    #expect(told.contains(words) && t.line.creates > 0,"\(seed)")
    let stopped = try #require(seed.range(of:"The action did not run."),"\(seed)"), ran = try #require(seed.range(of:"\"succeeded\""),"\(seed)")
    #expect(stopped.lowerBound < ran.lowerBound && d.posts == 1)
    await d.end()
}

// Control. A stop with nothing after it: the new connection is told, and Tandem starts nothing by itself.
@MainActor @Test(arguments:["drop","renewal"]) func aStopWithNoLaterEventStands(loss: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    #expect(try await d.send { await d.pass(1000); d.app.bubble.choose(false) })
    try await d.reconnect(planned:loss == "renewal")
    await d.pass(6000)
    let seed = t.seeds.last?.joined(separator:"\n") ?? ""
    #expect(seed.contains("The action did not run.") && !seed.contains("succeeded") && t.line.creates == 0 && d.posts == 0 && d.cards == 1,"\(seed)")
    await d.end()
}

// The model calls a stopped send done. Nothing refuses it. The reply and the saved record keep what happened.
@MainActor @Test func aClaimOfDoneIsKeptApartFromWhatRan() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Tandem-claim-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), t = Talk(memory:store)
    try await t.start()
    try await t.loop.submit("Send the sample letter")
    try await t.create("Send the sample letter")
    try await t.review("send")
    try #require(t.allowed == 0 && t.loop.board.isDeclined("t1"))
    try await t.tasks(["op":"done","id":"t1","result":"Letter sent"])
    #expect(t.loop.board.items.first?.state == .done)
    let reply = String(decoding:try JSONSerialization.data(withJSONObject:t.line.sent),as:UTF8.self)
    #expect(reply.contains("tandem_record") && reply.contains("approved_actions_after"))
    await t.finish()
    let entry = try #require(try MemoryStore(directory:folder,enabled:true).tasks.first { $0.title == "Send the sample letter" })
    #expect(entry.reason == .paused && entry.unverified == true && !entry.finished && !entry.interrupted)
    #expect(entry.summary == "Reported by the assistant, not confirmed by Tandem: Letter sent. Tandem's record: the card was stopped, no approved action ran afterwards.")
}

// Owner decision, December 31, 10:16: speech never ends pending input. The model's stop does, and so do
// the user's own controls. Live hears the words during the card and opens a second response for them.
private extension Desk {
    // One call of a response that is already open.
    func call(_ name: String,_ id: String,in response: String?,arguments: Object = [:]) {
        var event: Object = ["type":"response.output_item.done","item":["type":"function_call","name":name,"call_id":id,
            "arguments":String(decoding:try! JSONSerialization.data(withJSONObject:arguments),as:UTF8.self)] as Object]
        event["response_id"] = response
        t.line.emit(event)
    }
    func press(x: Int = 60,y: Int = 30,effect: String = "external",count: Int = 1) -> Object {
        let frame = "f_\(t.line.frames)"
        w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:w.screen))
        var packet: Object = ["frame_id":frame,"effect":effect,"commands":Array(repeating:["do":"click","x":x,"y":y] as Object,count:count)]
        if effect == "external" { packet["send"] = ["kind":"message","authority":"ordinary","recipient":w.box.to,"body":w.box.body] as Object }
        return packet
    }
    // The user speaks over an open card. The words end nothing: the model hears them and calls stop.
    func voiceStop(_ words: String,_ response: String = "heard") async throws {
        try await t.say(words)
        #expect(app.decision.pending,"words alone ended the card")
        t.delegate(response); t.created(response)
        call("stop","halt-" + response,in:response); complete(response)
        try await t.drain(); await settle()
        #expect(!app.decision.pending && output("halt-" + response)?["status"] as? String == "stopped","\(why)")
    }
    func complete(_ response: String) { t.line.emit(["type":"response.completed","response":["id":response]]) }
    func output(_ call: String) -> Object? {
        let texts = t.lines.flatMap(\.sent).compactMap { $0["item"] as? Object }.filter { $0["call_id"] as? String == call }
            .compactMap { ($0["output"] as? [Object])?.first?["text"] as? String }
        return texts.first.flatMap { try? JSONSerialization.jsonObject(with:Data($0.utf8)) as? Object }
    }
    func statuses(_ call: String) -> [String] { (output(call)?["results"] as? [Object] ?? []).compactMap { $0["status"] as? String } }
    var told: String { String(decoding:try! JSONSerialization.data(withJSONObject:t.lines.last!.sent,options:.withoutEscapingSlashes),as:UTF8.self) }
    func settle() async { for _ in 0..<2_000 { await Task.yield() } }
}

@MainActor @Test(arguments:["sound","words","words that say stop","sound, then words","words, delegated","words that say stop, delegated"],
                 ["click","return"].flatMap { how in [100,2000,4900].map { (how,$0) } })
func speechNeverClosesACard(speech: String,at: (String,Int)) async throws {
    let (how,ms) = at, d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let words = speech.contains("stop") ? "Stop, please" : "The weather is nice"
    let opened = try await d.send(how) {
        await d.pass(ms)
        if speech.hasPrefix("sound") { t.line.emit(["type":"input_audio_buffer.speech_started","event_id":"one"]); try await t.drain() }
        if speech.contains("words") { try await t.say(words) }
        if speech.hasSuffix("delegated") { t.delegate("heard"); t.created("heard"); d.complete("heard"); try await t.drain() }
        #expect(d.app.decision.pending && t.loop.microphoneMuted == false)
        await d.pass(4950 - ms)
        #expect(d.app.decision.pending && d.posts == 0)
        await d.pass(50); await d.settle()
        #expect(!d.app.decision.pending && d.posts == 1,"\(d.why)")
    }
    #expect(opened,"\(d.why)")
    #expect(d.cards == 1 && d.posts == 1 && d.panel.cards.last?.seconds == 5,"\(d.why)")
    // Whether Live delegated the words or not, the model has them with the result.
    if speech.contains("words") { #expect(d.output("send1")?["heard_since_timer"] as? String == words,"\(d.why)") }
    #expect(d.statuses("send1") == ["ok"] || d.statuses("send1") == ["succeeded"],"\(d.statuses("send1"))")
    await d.end()
}

// Stop, then the corrected send in the same response, as in "no, at three".
@MainActor @Test(arguments:["named","unnamed","named, before the words"],["click","return"].flatMap { how in [100,2000,4900,4950].map { (how,$0) } })
func theModelsStopClosesTheCard(identity: String,at: (String,Int)) async throws {
    let (how,ms) = at, d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let opened = try await d.send(how) {
        await d.pass(ms)
        let early = identity.hasSuffix("before the words")
        if !early { try await t.say("No, at three") }
        t.delegate("heard"); t.created("heard")
        d.call("stop","halt",in:identity == "unnamed" ? nil : "heard")
        try await t.drain(); await d.settle()
        #expect(!d.app.decision.pending && d.posts == 0)
        if early { try await t.say("No, at three"); try await t.drain() }
    }
    #expect(opened,"\(d.why)")
    #expect(d.posts == 0 && d.cards == 1)
    #expect(d.statuses("send1") == ["skipped"],"\(d.statuses("send1"))")
    let halted = try #require(d.output("halt"))
    #expect(halted["status"] as? String == "stopped")
    let cancelled = try #require((halted["cancelled"] as? [Object])?.first)
    #expect(cancelled["call_id"] as? String == "send1" && cancelled["ran"] as? Int == 0 && cancelled["not_run"] as? Int == 1)
    #expect(!t.answers.contains("Stopped by request"))
    guard identity != "named, before the words" else { await d.end(); return }
    d.w.box.body = "At three"
    d.call("act","fixed",in:"heard",arguments:d.press()); d.complete("heard")
    try await t.until("second card") { d.cards == 2 }
    await d.settle(); await d.silence(); await d.settle()
    #expect(d.posts == 1 && d.panel.cards.last?.text.contains("At three") == true,"\(d.why)")
    #expect(d.statuses("fixed") == ["succeeded"] || d.statuses("fixed") == ["ok"],"\(d.output("fixed") ?? [:])")
    await d.end()
}

// The model gets a turn after its stop, and its answer reaches the user.
@MainActor @Test(arguments:["card","nothing open"]) func theModelAnswersAfterItsStop(open: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    func halt() async throws {
        try await t.say("Stop"); t.delegate("heard"); t.created("heard")
        d.call("stop","halt",in:"heard"); d.complete("heard"); try await t.drain(); await d.settle()
    }
    var creates = t.line.creates
    if open == "card" { try await d.send { creates = t.line.creates; await d.pass(1000); try await halt() } } else { try await halt() }
    #expect(d.output("halt")?["status"] as? String == "stopped" && t.line.creates == creates + 1)
    t.created("after")
    t.line.emit(["type":"response.output_text.done","response_id":"after","text":"I did not send it."]); d.complete("after")
    try await t.drain()
    // Beside an answer about a card that did not run stands Tandem's own record, after a spoken stop too.
    let record = "\nTandem's record: a card was shown and the assistant called stop. The action did not run. 0 inputs were posted."
    #expect(t.answers.last == "I did not send it." + (open == "card" ? record : "") && d.posts == 0,"\(t.answers)")
    await d.end()
}

// The press has happened. The stop says so.
@MainActor @Test(arguments:["click","return"]) func aStopAfterThePressSaysItRan(how: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    var held = false
    t.settle = { try await t.until("release") { !held }; return true }
    let opened = try await d.send(how) {
        held = true
        await d.silence(); await d.settle()
        #expect(d.posts == 1)
        try await t.say("Stop"); t.delegate("heard"); t.created("heard"); d.call("stop","halt",in:"heard"); try await t.drain()
        held = false
    }
    #expect(opened,"\(d.why)")
    try await t.until("both results") { d.output("halt") != nil && d.output("send1") != nil }
    #expect(d.posts == 1 && ["succeeded","ok"].contains(d.statuses("send1").first ?? ""))
    let done = (d.output("halt")?["completed"] as? [Object])?.first
    #expect(done?["call_id"] as? String == "send1" && done?["ran"] as? Int == 1,"\(d.output("halt") ?? [:])")
    #expect((d.output("halt")?["cancelled"] as? [Object])?.isEmpty == true)
    await d.end()
}

// Three clicks in one batch and two calls behind it. The stop arrives with the first click.
@MainActor @Test func aStopKeepsWhatRanAndEndsTheRest() async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    d.w.box.onDown = {
        d.w.box.onDown = nil
        t.delegate("heard"); t.created("heard"); d.call("stop","halt",in:"heard")
    }
    t.created("work")
    for (id,count) in [("first",3),("second",1),("third",1)] { d.call("act",id,in:"work",arguments:d.press(x:20,y:70,effect:"none",count:count)) }
    try await t.say("Stop")
    try await t.until("results") { ["first","second","third","halt"].allSatisfy { d.output($0) != nil } }
    await d.settle()
    #expect(d.w.box.other < 3 && t.reviewExecutor.heldCount == 0,"\(d.w.box.other)")
    #expect(d.statuses("first").filter { $0 == "succeeded" }.count <= d.w.box.other && d.output("first").map { !String(describing:$0).contains("user_input") } == true,"\(d.output("first") ?? [:]) \(d.w.box.other)")
    #expect(d.statuses("first").count == 3 && d.statuses("first").last != "succeeded" && d.statuses("first").last != "ok","\(d.statuses("first"))")
    #expect(["second","third"].allSatisfy { d.output($0)?["status"] as? String == "interrupted" && d.output($0)?["posted_events"] as? Int == 0 })
    let list = (d.output("halt")?["cancelled"] as? [Object] ?? []).compactMap { $0["call_id"] as? String }
    #expect(Set(list) == ["first","second","third"],"\(d.output("halt") ?? [:])")
    // The session goes on. The next command runs.
    let before = d.w.box.other
    try await t.plain("next",arguments:String(decoding:JSONSerialization.data(withJSONObject:d.press(x:20,y:70,effect:"none")),as:UTF8.self))
    #expect(d.w.box.other == before + 1 && t.lines.count == 1)
    await d.end()
}

// The first response was replaced by the one that serves the words. Its own later stop or act changes nothing.
@MainActor @Test(arguments:["stop","act"]) func aReplacedResponseCannotStopOrAct(late: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let before = d.cards
    t.created("old"); d.call("act","sending",in:"old",arguments:d.press())
    try await t.until("card") { d.cards == before + 1 }
    await d.settle(); await d.pass(1000)
    try await t.say("And the weather?"); t.delegate("heard"); t.created("heard"); try await t.drain()
    d.call(late,"late",in:"old",arguments:late == "act" ? d.press() : [:]); try await t.drain()
    #expect(d.output("late")?["reason"] as? String == "stale_response" && d.app.decision.pending)
    d.complete("old"); d.complete("heard"); await d.silence(); await d.settle()
    #expect(d.posts == 1 && d.cards == before + 1,"\(d.why)")
    await d.end()
}

// A second act without a stop waits behind the open card. Each opens its own.
@MainActor @Test func aSecondActWaitsItsTurn() async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let opened = try await d.send {
        await d.pass(1000)
        try await t.say("And tell Robin at three"); t.delegate("heard"); t.created("heard")
        d.call("act","also",in:"heard",arguments:d.press(x:20,y:70,effect:"none")); d.complete("heard"); try await t.drain()
        #expect(d.app.decision.pending && d.w.box.other == 0)
        await d.silence()
    }
    #expect(opened,"\(d.why)")
    try await t.until("second") { d.output("also") != nil }
    #expect(d.posts == 1 && d.w.box.other == 1,"\(d.output("also") ?? [:])")
    await d.end()
}

// The user's own controls still end a card at once, at every point of the five seconds.
@MainActor @Test(arguments:["typed","escape","button","keys","pointer"],[100,2000,4900]) func theUsersOwnControlsEndACard(control: String,ms: Int) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let opened = try await d.send {
        await d.pass(ms)
        switch control {
        case "typed": try await t.loop.steer("Wait")
        case "escape": await d.escape()
        case "button": d.app.stop(control:.menu)
        case "keys": d.input(.keyDown,key:0); d.input(.keyUp,key:0); try? t.loop.checkInput()
        default: d.input(.mouseDown); d.input(.mouseUp); try? t.loop.checkInput()
        }
        await d.settle()
        #expect(!d.app.decision.pending)
        await d.pass(6000)
    }
    #expect(opened,"\(d.why)")
    #expect(d.posts == 0 && d.cards == 1,"\(d.why)")
    await d.end()
}

// A payment waits for a click on Yes. A spoken yes changes nothing. The model can still close the card.
@MainActor @Test(arguments:["payment","deletion"],["spoken yes","model stop"]) func aYesNoCardIsNotAnsweredByVoice(effect: String,how: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let opened = try await d.send(effect:effect) {
        await d.pass(1000)
        try await t.say("Yes, do it"); t.delegate("heard"); t.created("heard"); try await t.drain()
        #expect(d.app.decision.pending && d.posts == 0)
        if how == "model stop" { d.call("stop","halt",in:"heard"); try await t.drain(); await d.settle(); #expect(!d.app.decision.pending) }
        else { await d.pass(3000); #expect(d.app.decision.pending && d.posts == 0); d.app.bubble.choose(true); await d.pass(50) }
    }
    #expect(opened,"\(d.why)")
    #expect(d.posts == (how == "model stop" ? 0 : 1),"\(d.why)")
    if how == "model stop" { #expect(d.output("halt")?["status"] as? String == "stopped" && d.statuses("send1") == ["skipped"]) }
    await d.end()
}

// Live never opened a response for the words. The model gets them with the running call, or by a
// handover once the answer is out.
@MainActor @Test(arguments:["during a click","between two actions","after the last action"]) func wordsLiveNeverDelegatedReachTheModel(when: String) async throws {
    let d = Desk(), t = d.t, words = "Also open the calendar"
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    func click(_ id: String) async throws {
        try await t.plain(id,arguments:String(decoding:JSONSerialization.data(withJSONObject:d.press(x:20,y:70,effect:"none")),as:UTF8.self))
    }
    if when == "during a click" { d.w.box.onDown = { d.w.box.onDown = nil; t.line.emit(["type":"session.input_transcript.delta","delta":words]) } }
    try await click("one")
    if when == "during a click" { #expect(d.output("one")?["heard_since_timer"] as? String == words) }
    else {
        t.created("next"); try await t.drain()
        try await t.say(words)
        if when == "between two actions" {
            d.call("act","two",in:"next",arguments:d.press(x:20,y:70,effect:"none")); d.complete("next")
            try await t.until("two") { d.output("two") != nil }
            #expect(d.w.box.other == 2 && d.output("two")?["heard_since_timer"] as? String == words,"\(d.output("two") ?? [:])")
        } else {
            t.line.emit(["type":"response.output_text.done","response_id":"next","text":"Done."]); d.complete("next")
            try await t.drain(); await d.pass(6000); try await t.drain()
            #expect(d.told.contains("The user's words: " + words),"\(d.told.suffix(900))")
        }
    }
    // Said once.
    #expect(d.told.components(separatedBy:words).count == 2)
    await d.end()
}

// The connection goes while the card is open and after the user spoke. Nothing is posted by itself.
// The new connection has the words, and its first proposal opens a card.
@MainActor @Test(arguments:["drop","renewal"],["delegated","not delegated","stopped by the model"]) func wordsSurviveALossDuringTheCard(loss: String,how: String) async throws {
    let d = Desk(), t = d.t, words = "No, at three"
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let count = t.lines.count
    let opened = try await d.send {
        await d.pass(1000)
        try await t.say(words)
        if how != "not delegated" { t.delegate("heard"); t.created("heard"); try await t.drain() }
        if how == "stopped by the model" { d.call("stop","halt",in:"heard"); try await t.drain(); await d.settle() }
        if loss == "renewal" { t.line.emit(["type":"error","error":["message":"Backend response input history is limited to 128 items."]]) } else { t.line.close() }
        try await t.until("gap") { t.log.count("connection_ended") == count }
    }
    #expect(opened,"\(d.why)")
    if loss == "drop" { t.clock.advance(.seconds(count)) }
    try await t.until("connection") { t.lines.count == count + 1 }
    t.line.emit(["type":"session.started"]); t.line.legacyActions = false
    try await t.until("first frame") { t.line.frames > 0 }
    try await t.drain(); await d.pass(6000); try await t.drain()
    #expect(d.posts == 0 && d.cards == 1)
    #expect((d.told + (t.seeds.last?.joined() ?? "")).contains(words) && t.line.creates == 1,"\(t.line.creates) \(d.told.suffix(900))")
    d.w.box.body = "At three"
    #expect(try await d.send() && d.posts == 1,"\(d.why)")
    await d.end()
}

// Words that no response has answered get exactly one response on the next connection. Words that
// were answered get none, and no act runs twice.
@MainActor @Test(arguments:["during a card","during an act","after a finished act","after a finished send","after the answer","answered",
                             "silent reply","voice reply, then silence","late transcript","only a task call","over the answer"],
                 ["drop","renewal","two drops"].flatMap { loss in [false,true].map { (loss,$0) } })
func unansweredWordsGetOneResponseAfterALoss(when: String,how: (String,Bool)) async throws {
    let (loss,delegated) = how, d = Desk(), t = d.t, words = "Please open the calendar"
    let answered = ["answered","silent reply","voice reply, then silence","late transcript","only a task call"]
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    func speak0() async throws { try await t.say(words) }
    func speak() async throws {
        try await t.say(words)
        if delegated { t.delegate("heard"); try await t.drain() }
    }
    var before = 0
    func cut() {
        before = t.lines.count
        if loss == "renewal" { t.line.emit(["type":"error","error":["message":"Backend response input history is limited to 128 items."]]) } else { t.line.close() }
    }
    func gap() async throws { try await t.until("gap") { t.log.count("connection_ended") == before } }
    func lose() async throws { cut(); try await gap() }
    func back() async throws {
        if loss != "renewal" { t.clock.advance(.seconds(before)) }
        try await t.until("connection") { t.lines.count == before + 1 }
        t.line.emit(["type":"session.started"]); t.line.legacyActions = false
        try await t.until("first frame") { t.line.frames > 0 }
        try await t.drain()
    }
    func click(_ id: String) async throws {
        try await t.plain(id,arguments:String(decoding:JSONSerialization.data(withJSONObject:d.press(x:20,y:70,effect:"none")),as:UTF8.self))
    }
    switch when {
    case "during a card":
        try await d.send { await d.pass(1000); try await speak(); try await lose() }
    case "during an act":
        var held = false
        t.settle = { try await t.until("release") { !held }; return true }
        held = true
        t.created("one"); d.call("act","one",in:"one",arguments:d.press(x:20,y:70,effect:"none")); d.complete("one")
        try await t.until("click") { d.w.box.other == 1 }
        try await speak(); cut(); await d.settle()
        held = false
        try await gap()
    case "after a finished act": try await click("one"); try await speak(); try await lose()
    case "after a finished send": try await d.send(); try await speak(); try await lose()
    default:
        try await click("one"); try await t.look("see"); try await d.reply("Done.")
        func say(_ text: String) { t.line.emit(["type":"response.output_text.done","response_id":"heard","text":text]) }
        switch when {
        case "late transcript":
            // The text of the speech follows the response that Live made from it.
            try await t.say("Please open"); t.delegate("heard"); t.created("heard"); try await t.say(" the calendar")
            say("It is open."); d.complete("heard")
        case "over the answer":
            t.delegate("heard"); try await t.say("What is open?"); t.created("heard"); say("Notes."); try await speak0(); d.complete("heard")
        case "voice reply, then silence":
            try await speak0(); try await t.voice("It is open already."); let asked = t.line.creates
            await d.pass(6000); try await t.drain()
            #expect(t.line.creates == asked + 1)        // Tandem hands the words over by itself.
            t.created("heard"); d.complete("heard")
        case "after the answer": try await speak()
        default:
            try await speak(); if !delegated { t.delegate("heard") }
            t.created("heard")
            if when == "answered" { say("It is open.") }
            if when == "only a task call" {
                d.call("tasks","list",in:"heard",arguments:["op":"list"]); d.complete("heard"); try await t.drain()
                t.created("last"); d.complete("last")
            } else { d.complete("heard") }
        }
        try await t.drain()
        try await lose()
    }
    let clicks = d.w.box.other, posts = d.posts
    try await back()
    if loss == "two drops" { try await lose(); try await back() }
    for _ in 0..<2 { await d.pass(6000); try await t.drain() }
    let all = d.told   // The seed is the first message of the new connection.
    #expect(t.line.creates == (answered.contains(when) ? 0 : 1),"\(t.line.creates) \(d.told.suffix(700))")
    #expect(all.components(separatedBy:words).count == 2,"\(all)")
    #expect(d.w.box.other == clicks && d.posts == posts && t.lines.last!.executed.isEmpty)
    await d.end()
}

// An hour of talk that Live answers aloud. Each exchange is closed, so nothing of it is pending
// after a renewal, and what is kept for a handover does not grow.
@MainActor @Test(arguments:["drop","renewal"]) func anHourOfTalkLeavesNothingPending(loss: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    try await d.reply("Ready.")
    for i in 1...60 {
        try await t.say("Small talk number \(i)"); try await t.voice("Yes, number \(i).")
        await d.pass(6000); try await t.drain()
        t.created("quiet\(i)"); d.complete("quiet\(i)"); try await t.drain()
        #expect(t.brain.since.unserved.isEmpty,"\(i)")
    }
    let lines = t.lines.count
    if loss == "drop" { try await t.drop() } else {
        t.line.emit(["type":"error","error":["message":"Backend response input history is limited to 128 items."]])
        try await t.until("connection") { t.lines.count == lines + 1 }
        t.line.emit(["type":"session.started"]); try await t.until("first frame") { t.line.frames > 0 }
    }
    for _ in 0..<2 { await d.pass(6000); try await t.drain() }
    #expect(t.line.creates == 0 && !d.told.contains("No assistant has responded to it yet"),"\(d.told.suffix(500))")
    #expect(d.told.contains("Small talk number 60"))
    await d.end()
}

// The same rule without a loss: words that nothing has answered are handed over once, after the usual
// quiet, wherever they were said. Answered words are not, and no act runs again.
@MainActor @Test(arguments:["paused, nothing open","takeover in mid-sentence","over the answer to earlier words",
                            "over an answer, after a takeover","answered","answered aloud by Live","late transcript",
                            "then muted","a voice reply between two halves","Live delegates late, before","Live delegates late, after","Live delegates late, first"])
func wordsNothingHasAnsweredAreHandedOverOnce(when: String) async throws {
    let d = Desk(), t = d.t, words = "Please open the calendar"
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    try await d.reply("Ready.")
    func say(_ text: String,_ id: String) { t.line.emit(["type":"response.output_text.done","response_id":id,"text":text]) }
    func touch() { d.input(.mouseDown); d.input(.mouseUp); try? t.loop.checkInput() }
    var asked = t.line.creates, expected = 1
    switch when {
    case "paused, nothing open":
        // As Loop.attempt connects it: speech ends the pause.
        t.brain.onResumeSpeech = { [loop = t.loop] in
            guard loop.resume(control:.voice) else { return false }
            loop.onResumeSpeech?(); return true
        }
        touch(); #expect(t.loop.paused)
        try await t.say(words)
    case "takeover in mid-sentence":
        try await t.say("Please open"); touch(); await d.settle(); try await t.say(" the calendar")
    case "over the answer to earlier words":
        try await t.say("What is open?"); await d.pass(6000); #expect(t.line.creates == asked + 1)
        t.created("first"); try await t.drain(); try await t.say(words); say("Notes.","first"); d.complete("first"); try await t.drain()
        asked += 1
    case "over an answer, after a takeover":
        try await t.say("What is open?"); touch(); await d.pass(6000); #expect(t.line.creates == asked + 1)
        asked = t.line.creates
        t.created("first"); try await t.drain(); try await t.say(words); say("Notes.","first"); d.complete("first"); try await t.drain()
    case "then muted":
        try await t.say(words); t.loop.setMicrophoneMuted(true)
    case "a voice reply between two halves":
        try await t.say("Please open"); try await t.voice("Okay."); try await t.say(" the calendar")
    case "Live delegates late, before","Live delegates late, after","Live delegates late, first":
        // Tandem has handed the words over. Then Live delegates the same words by itself.
        try await t.say(words); await d.pass(6000); #expect(t.line.creates == asked + 1); asked += 1; expected = 0
        let order = when.components(separatedBy:", ")[1], answers = t.answers.count
        if order == "after" { t.created("ours") }
        t.delegate("live"); try await t.drain()
        let ids = order == "first" ? ["live","ours"] : ["ours","live"]
        // Live's own begins first here. Both have begun before one of them acts.
        if order == "first" { ids.forEach(t.created); try await t.drain() }
        for id in ids {
            if order == "before" || order == "after" && id == "live" { t.created(id) }
            d.call("act","act " + id,in:id,arguments:d.press(x:20,y:70,effect:"none")); d.complete(id); try await t.drain()
        }
        #expect(d.w.box.other == 1 && d.statuses("act " + (order == "first" ? "live" : "ours")) == ["succeeded"],"\(d.w.box.other)")
        t.created("last"); say("It is open.","last"); d.complete("last"); try await t.drain()
        #expect(t.answers.count == answers + 1)
        asked += 1      // The result of the act.
    case "late transcript":
        try await t.say("Please open"); t.delegate("one"); t.created("one"); try await t.say(" the calendar")
        say("It is open.","one"); d.complete("one"); try await t.drain(); expected = 0
    default:
        try await t.say(words); t.delegate("one"); t.created("one"); try await t.drain()
        if when == "answered" { say("It is open.","one") }
        else { try await t.voice("It is open.") }
        d.complete("one"); try await t.drain(); expected = 0
    }
    let posts = d.posts
    await d.pass(9000); try await t.drain()
    #expect(t.line.creates == asked + expected,"\(t.line.creates) \(asked) \(d.told.suffix(900))")
    if expected == 1 {
        // A picture's takeover note can name them too. They are handed over once.
        #expect(d.told.contains(words) && d.told.components(separatedBy:"The user's words: " + words).count <= 2,"\(d.told.suffix(1500))")
        t.created("late"); say("It is open.","late"); d.complete("late"); try await t.drain()
        await d.pass(9000); try await t.drain()
        #expect(t.line.creates == asked + 1 && t.answers.last == "It is open.")
    }
    #expect(d.posts == posts && t.loop.requests.filter { $0.contains("calendar") }.count == 1,"\(t.loop.requests)")
    await d.end()
}

// Words said around a pause or a gap in the connection still get their one request.
@MainActor @Test(arguments:["paused, a cancelled response still open","muted in the gap","touched in the gap","paused, then a drop"])
func aPauseOrAMuteTakesNoWordsBack(when: String) async throws {
    let d = Desk(), t = d.t, words = "Please open the calendar"
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    try await d.reply("Ready.")
    func touch() { d.input(.mouseDown); d.input(.mouseUp); try? t.loop.checkInput() }
    if when.hasPrefix("paused, a") {
        t.brain.onResumeSpeech = { [loop = t.loop] in
            guard loop.resume(control:.voice) else { return false }
            loop.onResumeSpeech?(); return true
        }
        try await t.say("What is open?"); await d.pass(6000); t.created("open"); try await t.drain()
        touch(); #expect(t.loop.paused)
        try await t.say(words); d.complete("open"); try await t.drain()
    } else {
        if when == "paused, then a drop" { touch(); #expect(t.loop.paused) }
        try await t.say(words)
        t.line.close()
        try await t.until("gap") { t.log.count("connection_ended") == 1 }
        if when.hasPrefix("muted") { t.loop.setMicrophoneMuted(true) } else if when.hasPrefix("touched") { touch() }
        t.clock.advance(.seconds(1))
        try await t.until("connection") { t.lines.count == 2 }
        t.line.emit(["type":"session.started"]); try await t.drain()
        if !when.hasPrefix("muted") { try? await t.until("resumed") { t.clock.advance(.milliseconds(50)); return !t.loop.paused } }
    }
    let line = t.line, before = when.hasPrefix("paused, a") ? line.creates : 0
    await d.pass(12_000); try await t.drain()
    #expect(t.line.creates == before + 1,"\(t.line.creates) \(before)")
    #expect(d.told.contains(words) || t.seeds.last?.joined().contains(words) == true)
    // They were interrupted, so a reply in text only brings one reminder. The reply to that closes them.
    try await d.reply("It is open.")
    let asked = t.line.creates
    #expect(asked == before + 2 && d.told.contains(LiveBrain.reminderNote.prefix(60)))
    try await d.reply("It is open.")
    await d.pass(12_000); try await t.drain()
    #expect(t.line.creates == asked,"\(t.line.creates) \(asked)")
    await d.end()
}

// The recheck after a touch carries the words. It can be cut off before anyone has answered. They are asked about again, once.
@MainActor @Test(arguments:["touched again","dropped","touched, then dropped","touched at once"])
func aRecheckThatIsCutOffKeepsTheWords(how: String) async throws {
    let d = Desk(), t = d.t, words = "Please open the calendar"
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    try await d.reply("Ready.")
    func touch() { d.input(.mouseDown); d.input(.mouseUp); try? t.loop.checkInput() }
    func still() async throws { try await t.until("resumed") { t.clock.advance(.milliseconds(50)); return !t.loop.paused } }
    let start = t.line.creates
    try await t.say(words)
    touch(); #expect(t.loop.paused)
    try await still()
    if how != "touched at once" {
        try await t.until("the recheck") { t.clock.advance(.milliseconds(50)); return t.line.creates > start }
        #expect(t.line.creates == start + 1)
    }
    let line = t.line, before = line.creates
    if how != "dropped" { touch(); #expect(t.loop.paused) }
    if how.hasSuffix("dropped") {
        t.line.close()
        try await t.until("gap") { t.log.count("connection_ended") == 1 }
        t.clock.advance(.seconds(1))
        try await t.until("connection") { t.lines.count == 2 }
        t.line.emit(["type":"session.started"]); try await t.drain()
    }
    if how != "dropped" { try await still() }
    await d.pass(12_000); try await t.drain()
    #expect(t.line.creates - (t.line === line ? before : 0) == 1,"\(t.line.creates) \(before)")
    let given = t.line === line ? d.told : t.line.messages.joined(separator:"\n") + (t.seeds.last?.joined(separator:"\n") ?? "")
    #expect(given.contains(words),"\(given.suffix(600))")
    try await d.reply("It is open."); await d.pass(1000); try await t.drain()
    let asked = t.line.creates
    // One reminder, and its reply closes them. Every one of these rechecks had gone out before it was cut off.
    #expect(before == start + 1 && d.told.contains(LiveBrain.reminderNote.prefix(60)))
    try await d.reply("It is open."); await d.pass(12_000); try await t.drain()
    #expect(t.line.creates == asked)
    await d.end()
}

// The words were part of the answer's request. A later sentence is a request of its own, and what ran is still told.
@MainActor @Test func aFinishedAnswerClosesItsRequest() async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    try await d.reply("Ready.")
    try await t.say("Send it."); await d.pass(6000)
    try await d.send()
    try await t.say(" And thank Robin.")            // Before the next response begins, which then has all of it.
    try await d.reply("Sent, with thanks.")
    await d.pass(9000); try await t.drain()
    let asked = t.line.creates
    try await t.say("What time is it?"); await d.pass(6000); try await t.drain()
    #expect(t.line.creates == asked + 1 && t.loop.requests.last == "What time is it?","\(t.loop.requests)")
    let last = try #require(t.line.messages.last)
    #expect(last.hasSuffix("The user's words: What time is it?") && last.contains("Just before, the user said: \"Send it. And thank Robin.\". ") && last.contains("succeeded. After that the user said: “And thank Robin.” The assistant has answered since.\nThe user's words"),"\(last)")
    try await d.reply("Noon.")
    await d.end()
}

// Words said over an act are lost with the connection before the reply. The new one learns what ran.
@MainActor @Test func restoredWordsComeWithWhatRan() async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    try await d.reply("Ready.")
    try await t.say("Send it."); await d.pass(6000)
    try await d.send { await d.pass(1000); try await t.say(" And thank Robin."); await d.silence() }
    #expect(d.posts == 1)
    try await d.reconnect(planned:false)
    await d.pass(6000); try await t.drain()
    let last = try #require(t.line.messages.last { $0.contains("said aloud") || $0.contains("said this aloud") })
    #expect(last.contains("What ran, was answered or was stopped") && last.contains("succeeded") && !last.contains("no work has run"),"\(last)")
    #expect(t.line.creates == 1 && d.posts == 1)
    try await d.reply("Sent.")
    await d.end()
}

// A mark that trails a finished request is no request. Nothing stays open for it, and a number keeps its sign.
@MainActor @Test(arguments:["after the answer","after the answer, at once","typed request running","before a number"])
func aLoneMarkOpensNothing(when: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    try await d.reply("Ready.")
    switch when {
    case "after the answer": try await t.say(".")
    case "after the answer, at once":
        try await t.say("What time is it?"); t.delegate("time"); t.created("time")
        t.line.emit(["type":"response.output_text.done","response_id":"time","text":"Noon."]); d.complete("time"); try await t.drain()
        try await t.say(".")
    case "before a number": try await t.say("-"); try await t.say("5 degrees"); #expect(t.loop.requests.last == "-5 degrees")
    default:
        try await t.loop.submit("Check the mail"); t.created("typed"); try await t.drain()
        try await t.say(".")
        t.line.emit(["type":"response.output_text.done","response_id":"typed","text":"Two new."]); d.complete("typed"); try await t.drain()
    }
    let creates = t.line.creates
    await d.pass(9000); try await t.drain()
    if when == "before a number" { #expect(t.line.creates == creates + 1); try await d.reply("Cold.") }
    else { #expect(t.line.creates == creates) }
    #expect(t.brain.settled && t.brain.idle && !t.loop.requests.contains("."),"\(t.answers) \(t.loop.requests)")
    try await d.reconnect(planned:false)
    await d.pass(9000); try await t.drain()
    #expect(t.line.creates == 0,"a lost connection asked again")
    await d.end()
}

// Restored words were answered. The same words said again are a request of their own, and the handover holds them.
@MainActor @Test func theSameWordsAgainAreHandedOver() async throws {
    let d = Desk(), t = d.t, words = "Please open the calendar"
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    try await d.reply("Ready.")
    try await t.say(words)
    try await d.reconnect(planned:false)
    func answer(_ id: String,_ text: String) async throws {
        t.delegate(id); t.created(id); t.line.emit(["type":"response.output_text.done","response_id":id,"text":text]); d.complete(id); try await t.drain()
    }
    try await answer("own","Open.")
    let asked = t.line.creates
    try await t.say("What time is it?"); try await answer("time","Noon.")
    try await t.say(words); await d.pass(9000); try await t.drain()
    #expect(t.line.creates == asked + 1 && t.line.messages.last?.contains("The user's words: " + words) == true,"\(t.line.messages.last ?? "")")
    try await d.reply("Open.")
    await d.end()
}

// "Do not" and "move this note." are cut apart by every event. The model gets the whole request or no handover, and
// never the second half alone. Without Live's own delegation, one handover is due unless a response began after all of it.
// Where a response that had "Do not" has answered, the rest is a new request, and the first half stands beside it as a fact.
@MainActor @Test(arguments:["before created","after created","during the answer","after the answer","after the answer, said before created",
                            "no earlier request","after its handover","across a drop","across a renewal","across a takeover","before a takeover","between two drops"])
func aRequestIsNeverHandedOverInPart(cut: String) async throws {
    let d = Desk(), t = d.t, whole = "Do not move this note."
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    try await d.reply("Ready.")
    if cut != "no earlier request" { try await t.say("What is open?"); await d.pass(6000) }
    func answer() async throws {
        t.line.emit(["type":"response.output_text.done","response_id":"older","text":"Notes."]); try await t.drain()
    }
    func end() async throws { d.complete("older"); try await t.drain() }
    func lose(_ renewal: Bool) async throws {
        let before = t.lines.count
        if renewal { t.line.emit(["type":"error","error":["message":"Backend response input history is limited to 128 items."]]) } else { t.line.close() }
        try await t.until("gap") { t.log.count("connection_ended") == before }
        if !renewal { t.clock.advance(.seconds(before)) }
        try await t.until("connection") { t.lines.count == before + 1 }
        t.line.emit(["type":"session.started"]); t.line.legacyActions = false
        try await t.until("first frame") { t.line.frames > 0 }
        try await t.drain()
    }
    func one() async throws { try await t.say(" Do not") }
    func two() async throws { try await t.say(" move this note.") }
    func begin() async throws { t.created("older"); try await t.drain() }
    switch cut {
    case "before created": try await one(); try await two(); try await begin(); try await answer(); try await end()
    case "after created": try await one(); try await begin(); try await two(); try await answer(); try await end()
    case "during the answer": try await begin(); try await one(); try await answer(); try await two(); try await end()
    case "after the answer": try await begin(); try await one(); try await answer(); try await end(); try await two()
    case "after the answer, said before created": try await one(); try await begin(); try await answer(); try await end(); try await two()
    case "no earlier request": try await one(); try await two()
    case "after its handover":          // The first half has gone out alone. The space comes in a piece of its own.
        try await begin(); try await answer(); try await end()
        try await one(); await d.pass(6000); try await t.say(" "); try await t.say("move this note.")
    case "across a takeover","before a takeover":
        // The first words are covered by the older answer. The user's hands come before or after the rest.
        t.brain.onResumeSpeech = { [loop = t.loop] in
            guard loop.resume(control:.voice) else { return false }
            loop.onResumeSpeech?(); return true
        }
        try await one(); try await begin(); try await answer(); try await end()
        if cut == "before a takeover" { try await two() }
        d.input(.mouseDown); d.input(.mouseUp); try? t.loop.checkInput(); await d.settle()
        if cut == "across a takeover" { try await two() }
    case "between two drops":
        try await begin(); try await answer(); try await end(); try await one(); try await lose(false); try await two(); try await lose(false)
        #expect(t.seeds.last?.last?.contains(whole) == true,"\(t.seeds.last ?? [])")
    default: try await begin(); try await answer(); try await end(); try await one(); try await lose(cut == "across a renewal"); try await two()
    }
    await d.pass(6000); try await t.drain()
    // Every text that names the second half names the first as well, a takeover note included.
    let texts = t.lines.flatMap(\.sent).compactMap { ($0["item"] as? Object)?["content"] as? [Object] }.flatMap { $0 }.compactMap { $0["text"] as? String }
    let ended = ["after the answer, said before created","across a takeover","before a takeover"].contains(cut)
    let fact = "Just before, the user said: \"What is open? Do not\". That was answered."
    for text in texts where text.contains("move this note") {
        #expect(ended ? text.replacingOccurrences(of:"\\\"",with:"\"").contains(fact) : text.contains(whole),"\(text)")
    }
    let handed = t.line.messages.filter { $0.contains("The user's words: ") && $0.contains("move this note") }
    let asked = cut == "between two drops" ? 1 : handed.count
    if cut.hasSuffix("takeover") { #expect(handed.count <= 1 && d.told.contains("move this note.")) }     // The app's own recheck can carry them.
    else { #expect(asked == (cut == "before created" ? 0 : 1),"\(handed)") }
    #expect(ended ? t.brain.currentRequest.trimmingCharacters(in:.whitespaces) == "move this note." : t.brain.currentRequest.contains(whole),"\(t.brain.currentRequest)")
    if !handed.isEmpty {
        t.created("late"); t.line.emit(["type":"response.output_text.done","response_id":"late","text":"I leave it."]); d.complete("late"); try await t.drain()
        #expect(t.answers.last == "I leave it.")
        let asked = t.line.creates
        await d.pass(9000); try await t.drain()
        #expect(t.line.creates == asked)
    }
    await d.end()
}

// A request that has run gets more words. They go out with the whole request and with what has run, and nothing runs twice.
@MainActor @Test(arguments:["during the act","after the result","after the answer began"])
func moreWordsAfterAnActNameWhatRan(when: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    try await d.reply("Ready.")
    try await t.say("Send it."); await d.pass(6000)
    let more = " And thank Robin."
    if when == "during the act" { try await d.send { await d.pass(1000); try await t.say(more); await d.silence() } } else { try await d.send() }
    #expect(d.posts == 1)
    if when == "after the result" { try await t.say(more) }
    t.created("two"); try await t.drain()
    if when == "after the answer began" { try await t.say(more) }
    t.line.emit(["type":"response.output_text.done","response_id":"two","text":"Sent."]); d.complete("two"); try await t.drain()
    await d.pass(6000); try await t.drain()
    let handed = t.line.messages.filter { $0.contains("The user's words: ") && $0.contains("thank Robin") }
    // The result carried them, or the response began after them: its answer covers them. Otherwise one handover.
    #expect(handed.count == (when == "after the answer began" ? 1 : 0),"\(handed)")
    for text in handed {
        #expect(text.contains("Send it. And thank Robin.") && text.contains("Action: act") && text.contains("succeeded") && text.contains("Assistant: Sent."),"\(text)")
        #expect(!text.contains("no work has run for it"))
    }
    #expect(d.told.contains("thank Robin") || handed.isEmpty)
    #expect(d.posts == 1)
    await d.end()
}
