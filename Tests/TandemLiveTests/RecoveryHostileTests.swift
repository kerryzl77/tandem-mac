import AppKit
import ClockSupport
import Testing
@testable import TandemInput
@testable import TandemCore
@testable import TandemLive
@testable import TandemSession
@testable import TandemApp

// After a card is cancelled or its result is lost: every word reaches the model in one request, and the
// next send opens an ordinary five-second card on its first proposal. One press for each card.
// The user cancels with Escape and then speaks. Words alone cancel nothing.
// Real: controller, card, loop, brain, review rules, ledger, executor.
// Faked: the panel's pixels, the transcript, the model's calls, the receiving app and macOS.
@MainActor private final class Panel: CountdownPanel {
    var canShowCountdown = true, cards = [(text:String,seconds:Int)]()
    func beginCountdown(_ label: String, seconds: Int, at point: CGPoint?) { cards.append((label,seconds)) }
    func countdown(_ seconds: Int) -> Bool { true }
    func endCountdown() {}
}

@MainActor private final class Bench {
    let w = Withdrawal(), panel = Panel(), app: Controller, key: Bool
    var t: Talk { w.t }
    var posts: Int { w.box.posts.count }
    var lose = false                                 // Once: the connection dies while an action reports its result.
    var cutOff = false                               // Once: the connection dies during the press, so its outcome is unknown.
    private var calls = 0
    init(key: Bool) {
        self.key = key
        _ = NSApplication.shared
        app = Controller(clock:w.t.clock)
        app.renderOffscreen = true
        app.offscreenCountdown = panel
        app.attach(w.t.loop,executor:w.t.reviewExecutor,voice:true)
        let shown = w.t.loop.onAnswer
        w.t.loop.onAnswer = { [unowned self] in w.t.answers.append($0); shown?($0) }
    }
    func start() async throws {
        try await w.start(source:"unused")
        t.loop.onReady?()
        t.decide = t.loop.reviewHandler(bridge:w.bridge,denyRisky:false) { [unowned self] in await app.confirm($0) }
        let run = t.dispatch
        t.dispatch = { [unowned self] act,approved in
            if cutOff {
                cutOff = false
                if let held = t.loop.guardEffect(act,approved:approved) { return held }
                _ = await w.bridge.run(act,ticket:t.reviewExecutor.generation,confirmed:approved)
                t.line.close()
                let result = BatchResult([.failed])
                t.loop.effectFinished(result)
                return result
            }
            let result = await run!(act,approved)
            if lose { lose = false; t.line.close() }
            return result
        }
    }
    func end(sourceLocation place: SourceLocation = #_sourceLocation) async {
        #expect(t.unasked.isEmpty,"nobody asked for these responses",sourceLocation:place)
        app.detach(); await t.finish()
    }
    func pass(_ ms: Int) async { for _ in 0..<(ms/50) { t.clock.advance(.milliseconds(50)); for _ in 0..<30 { await Task.yield() } } }
    func silence() async { for _ in 0..<400 where app.decision.pending { await pass(50) } }

    // The model proposes the message on the card. True if a card opened. Without `during` the user stays silent.
    @discardableResult func send(_ kind: String = "message",body: Bool = true,to: String? = nil,during: (() async throws -> Void)? = nil) async throws -> Bool {
        calls += 1
        let frame = "f_\(t.line.frames)", call = "send\(calls)", before = panel.cards.count
        w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:w.screen))
        let command: Object = key ? ["do":"key","chord":"return"] : ["do":"click","x":60,"y":30]
        var intent: Object = ["kind":kind,"authority":"ordinary","window_only":false,"recipient":to ?? w.box.to]
        if body { intent["body"] = w.box.body }
        let packet: Object = ["frame_id":frame,"commands":[command],"effect":"external","send":intent]
        let json = String(decoding:try JSONSerialization.data(withJSONObject:packet),as:UTF8.self)
        var done = false
        let job = Task { @MainActor in defer { done = true }; try? await t.plain(call,arguments:json) }
        for _ in 0..<6000 where panel.cards.count == before && !done { await Task.yield() }
        let opened = panel.cards.count > before
        if opened {
            for _ in 0..<50 { await Task.yield() }
            if let during { try await during() } else { await silence() }
        }
        await job.value
        return opened
    }
    // The model answers whatever is open.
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
    func look() async throws { calls += 1; try await t.look("look\(calls)") }
    // On an open card: the user presses Escape, then says these words.
    func cancel(_ words: String...) async throws {
        app.decision.resolve(false,source:.escape)
        for part in words { try await t.say(part) }
    }
    // The model offers the message that has just gone out. It gets a card of its own, the user presses No, and
    // the count of messages stays where it was.
    func offeredAgain(_ kind: String = "repeat",body: Bool = true) async throws {
        let before = posts, cards = panel.cards.count
        #expect(try await send(kind,body:body) { await self.pass(1000); self.app.bubble.choose(false) },"WHY \(reasons())")
        #expect(panel.cards.count == cards+1 && panel.cards.last?.seconds == 5 && posts == before,"WHY \(reasons())")
    }
    var requests: Int { t.lines.map(\.creates).reduce(0,+) }
    func told(_ words: String) -> Bool {
        t.lines.flatMap(\.sent).contains { item in
            (try? JSONSerialization.data(withJSONObject:item)).map { String(decoding:$0,as:UTF8.self).contains(words) } == true
        }
    }
    // How many texts on the newest connection contain these words.
    func toldNow(_ words: String) -> Int { t.line.messages.filter { $0.contains(words) }.count }
    // "renewal": the service says that its history is full, so the next connection starts at once.
    func lose(_ how: String) async throws {
        guard how == "renewal" else { return try await reconnect() }
        let count = t.lines.count
        t.line.emit(["type":"error","error":["message":"Backend response input history is limited to 128 items."]])
        try await t.until("connection") { t.lines.count == count+1 }
        t.line.emit(["type":"session.started"])
        try await t.until("first frame") { t.line.frames > 0 }
        try await t.drain()
    }
    // The words may be handed over at once, so the new connection need not come to rest first.
    func reconnect() async throws {
        let count = t.lines.count
        t.line.close()
        try await t.until("gap") { t.log.count("connection_ended") == count }
        t.clock.advance(.seconds(count))
        try await t.until("connection") { t.lines.count == count+1 }
        t.line.emit(["type":"session.started"])
        try await t.until("first frame") { t.line.frames > 0 }
        try await t.drain()
    }
    func reasons() -> String {
        t.lines.flatMap(\.rows).filter { ["decision","review_validated","duplicate_held","effect_held","timer_refused","cancelled_draft_held","local"].contains($0["type"] as? String ?? "") }
            .suffix(6).map { row in row.map { "\($0)=\($1)" }.sorted().joined(separator:",") }.joined(separator:" ; ")
            + " | " + t.log.rows.suffix(6).map { row in row.map { "\($0)=\($1)" }.sorted().joined(separator:",") }.joined(separator:" ; ")
    }
    func takeover() async throws {
        _ = try t.brain.pause()
        await pass(400)
        t.brain.resume()
        try await t.brain.reassess()        // The app always rechecks at once.
    }
    // The same user, later, asks again by typing. This must always work, once.
    func asksAgainAndGetsIt() async throws {
        let before = posts, cards = panel.cards.count
        try await t.loop.submit("Send it now.")
        try await look()
        let opened = try await send("repeat",body:false)
        #expect(opened && panel.cards.count == cards+1 && panel.cards.last?.seconds == 5,"WHY \(reasons()) VERDICT \(w.verdict.prefix(900))")
        #expect(panel.cards.last?.text.contains("Tab") == false)
        #expect(posts == before+1)
        try await look()
        try await offeredAgain(body:false)
        #expect(app.busy && !t.loop.paused)
    }
}

// Words after a cancelled card reached nobody.
// WORD RULE: case "takeoverInWords" is red until words that nothing has answered get their one request.
@MainActor @Test(arguments:["plain","takeover","takeoverInWords","twoTakeovers","longPause","drop","closing","early","late","wordless","afterApproval"],[false,true])
func wordsAfterACancelledCardAreAskedOnce(route: String,key: Bool) async throws {
    let b = Bench(key:key), t = b.t
    try await b.start()
    let first = b.requests
    // Between the approval and the press the user takes the Mac, then says why.
    if route == "afterApproval" { b.w.beforePress = { _ = try t.brain.pause(); t.brain.resume(); try await t.say("Wait") } }
    let shown = try await b.send {
        if route == "afterApproval" { await b.silence(); return }
        await b.pass(1100)
        if route == "wordless" { t.line.emit(["type":"input_audio_buffer.speech_started","event_id":"noise"]); try await t.drain() }
        try await b.cancel("Wait")
    }
    #expect(shown && b.posts == 0)
    switch route {
    case "takeover": await b.pass(250); try await b.takeover()
    case "takeoverInWords": try await t.say(" don't"); try await b.takeover(); try await t.say(" send that")
    case "twoTakeovers": await b.pass(250); try await b.takeover(); await b.pass(300); try await b.takeover()
    case "longPause": await b.pass(250); _ = try t.brain.pause(); await b.pass(9000); t.brain.resume(); try await t.brain.reassess()
    case "drop": await b.pass(300); try await b.reconnect()
    case "closing": t.created("closing"); try await t.drain(); await b.pass(3000)
        t.line.emit(["type":"response.output_text.done","response_id":"closing","text":"All right."])
        t.line.emit(["type":"response.completed","response":["id":"closing"]]); try await t.drain()
        // The card's result took the words along and brought the one request. The answer ends it.
        await b.pass(30_000); #expect(b.requests == first+1 && b.told("Wait"),"\(b.requests-first)"); await b.end(); return
    default: break
    }
    await b.pass(route == "closing" ? 30_000 : 6500)
    // The card's result takes "Wait" along. Each takeover and each new connection adds the app's one recheck.
    // Only words after that recheck (" send that") bring one request of their own.
    let asked = b.requests-first, more = ["takeover":1,"takeoverInWords":2,"twoTakeovers":2,"longPause":1,"drop":1][route] ?? 0
    #expect(asked == 1 + more && b.told("Wait") && (route != "takeoverInWords" || b.told("send that")),"first words: \(asked) requests")
    try await b.reply()
    let mark = b.requests
    if route == "early" { t.delegate("early") }
    try await t.say("Send it"," again.")
    // The announced response begins and looks. The one create that follows is for that result.
    if route == "early" { await b.pass(500); try await t.look("early") }
    await b.pass(6500)
    #expect(b.requests-mark == 1,"later words: \(b.requests-mark) requests")
    if route != "early" { #expect(b.told("Send it again.")) }
    if route == "late" { t.delegate("late"); try await t.drain(); await b.pass(6500); #expect(b.requests-mark == 1) }
    #expect(b.posts == 0 && b.panel.cards.count == 1)
    // The model has the words and proposes the message again.
    try await b.look()
    let again = try await b.send("repeat")
    #expect(again && b.panel.cards.last?.seconds == 5 && b.panel.cards.last?.text.contains("Tab") == false,"\(b.w.verdict.suffix(300))")
    #expect(b.posts == 1)
    try await b.look(); try await b.offeredAgain()
    await b.end()
}

// A cancelled card posts nothing. Whatever the user said next and whatever the model calls its new proposal, that
// proposal opens a card of its own, and the user's Escape ends that one too. Asking for it then sends it once.
@MainActor @Test(arguments:["plain","claim","claimBetweenWords","otherWordsPlain","claimThenWords","escape","no","takeover","renewal","typedPlain"],[false,true])
func aCancelledCardNeedsNewWordsAndTheClaim(route: String,key: Bool) async throws {
    let b = Bench(key:key), t = b.t
    try await b.start()
    _ = try await b.send {
        await b.pass(1100)
        switch route {
        case "escape": b.app.decision.resolve(false,source:.escape)
        case "no": b.app.bubble.choose(false)
        default: try await b.cancel("Wait")
        }
    }
    #expect(b.panel.cards.count == 1 && b.posts == 0)
    var claim = true
    switch route {
    case "plain": claim = false; t.delegate("d"); try await b.look()
    case "claim": t.delegate("d"); try await b.look()
    case "claimBetweenWords":                        // The response began before the later words.
        await b.pass(6500); try await b.look()
        try await t.say("Hang on")
    case "claimThenWords":                           // The words arrive on the open card.
        await b.pass(6500); try await b.reply()
        try await t.say("Send it again."); await b.pass(6500); try await b.look()
        try await b.send("repeat") { await b.pass(4900); try await b.cancel("No") }
        #expect(b.panel.cards.count == 2)
        t.delegate("no"); try await b.look()
    case "otherWordsPlain": claim = false
        await b.pass(6500); try await b.reply()
        try await t.say("What time is it?"); await b.pass(6500); try await b.look()
    case "typedPlain": claim = false; try await t.loop.submit("What time is it?"); try await b.look()
    case "takeover": await b.pass(250); try await b.takeover(); await b.pass(6500); try await b.look()
    case "renewal": t.delegate("d"); try await b.look(); try await t.drop(); await b.pass(6500)
        #expect(t.line.creates == 1)     // "Wait" has no answer yet, so the new connection asks once.
    default: try await b.look()
    }
    let cards = b.panel.cards.count
    #expect(try await b.send(claim ? "repeat" : "message") { await b.pass(1000); try await b.cancel() },"WHY \(b.reasons())")
    #expect(b.panel.cards.count == cards+1 && b.panel.cards.last?.seconds == 5 && b.posts == 0)
    #expect(b.w.verdict.contains("did not run") && !b.w.verdict.contains("Do you want"),"\(b.w.verdict.suffix(300))")
    try await b.reply("Not sent.")
    try await b.asksAgainAndGetsIt()
    await b.end()
}

// Live 488.473: after a reconnect, one click, kind repeat, ordinary, a recipient and no body was refused as authority.
@MainActor @Test(arguments:["asked","askedAloud","notAsked","twice","cancelled","noClaim","changed"],["readable click","readable return","unreadable click","unreadable return","typing click","typing return"])
func aClaimedRepeatAfterALostResult(route: String,place: String) async throws {
    let draft = String(place.split(separator:" ")[0]), key = place.hasSuffix("return")
    let b = Bench(key:key), t = b.t
    try await b.start()
    if draft == "typing" {
        b.lose = true; b.w.box.typing = false
        try? await b.w.act("none",[["do":"type","text":"call Rae"]])
    } else {
        b.lose = true
        #expect(try await b.send())
        #expect(b.posts == 1)
    }
    let went = b.posts
    b.w.box.hidden = draft == "unreadable"
    try await t.drop()
    await b.pass(500)
    switch route {
    case "notAsked": try await b.look()
    case "askedAloud": try await b.reply(); try await t.say("Send it again."); await b.pass(6500); try await b.look()
    case "changed": try await t.loop.submit("Tell them hello Bob."); b.w.box.body = "Hello Bob"; try await b.look()
    default: try await t.loop.submit("Send it again."); try await b.look()
    }
    let cards = b.panel.cards.count
    if route == "cancelled" {
        let opened = try await b.send("repeat",body:false) { await b.pass(2000); try await b.cancel("No") }
        #expect(opened && b.posts == went && b.panel.cards.count == cards+1)
        t.delegate("no"); try await b.look()
        try await b.offeredAgain(body:false)
        try await b.reply()
        try await b.asksAgainAndGetsIt()
        await b.end(); return
    }
    // Whatever the user said and whatever the model calls it: the first proposal opens one card, and silence sends it once.
    let opened = try await b.send(["noClaim","changed"].contains(route) ? "message" : "repeat",body:route == "changed")
    #expect(opened && b.panel.cards.count == cards+1 && b.panel.cards.last?.seconds == 5 && b.posts == went+1,"WHY \(b.reasons())")
    let card = b.panel.cards.last?.text ?? ""
    #expect(!card.contains("Tab"))
    // The first message went out before the loss. The card says so when this Mac can read that it is the same one.
    if draft == "readable" { #expect(card.contains("already posted") == (route != "changed"),"\(card)") }
    if draft == "typing" { #expect(!card.contains("already posted")) }
    if route == "twice" {
        try await b.look()
        try await b.offeredAgain(body:false)
        try await b.reply("Sent.")          // Ends the old request, so the next response answers the new one.
        try await b.asksAgainAndGetsIt()
    }
    #expect(b.app.busy)
    await b.end()
}

// Two separate requests for the same message on a healthy connection: two cards, two sends.
@MainActor @Test(arguments:["repeat","message"],[false,true])
func askingForTheSameMessageAgainSendsItAgain(kind: String,key: Bool) async throws {
    let b = Bench(key:key), t = b.t
    try await b.start()
    #expect(try await b.send())
    try await b.look(); try await b.reply("Sent.")
    for round in 1...2 {
        try await t.loop.submit("Send it once more."); try await b.look()
        let opened = try await b.send(kind)
        #expect(opened && b.posts == round+1,"WHY \(b.reasons())")
        try await b.look(); try await b.offeredAgain(kind)
        try await b.reply("Sent.")
    }
    await b.end()
}

// The user stops the card and says "Wait". Later they say "Send it again". Whether a request of Tandem's has carried
// "Wait", an answer has gone out or Live took the words itself: the first proposal after the new words gets the card.
@MainActor @Test(arguments:["answered","answered at once","answered by its delegation","begun","after a takeover, answered",
    "unanswered 3 s","unanswered 9 s","after a takeover, unanswered","1 s later","delegated","delegated and looked"],["click","return","hidden click","hidden return"])
func aLaterRequestGetsItsCard(order: String,place: String) async throws {
    let b = Bench(key:place.hasSuffix("return")), t = b.t
    b.w.box.hidden = place.hasPrefix("hidden")
    try await b.start()
    _ = try await b.send { await b.pass(1100); try await b.cancel("Wait") }
    #expect(b.posts == 0)
    if order.contains("takeover") { await b.pass(300); try await b.takeover() }
    if order.contains("delegat") { t.delegate("w"); if order.hasSuffix("looked") { try await t.look("w") } else { t.created("w"); try await t.drain() } }
    if order != "answered at once" { await b.pass(order == "1 s later" ? 1000 : order.hasSuffix("9 s") ? 9000 : 3000) }
    if order == "begun" { t.created("r"); try await t.drain() }
    if order.hasSuffix("answered at once") { t.delegate("w"); t.created("w") }
    if order == "answered at once" || order == "answered by its delegation" {
        t.line.emit(["type":"response.output_text.done","response_id":"w","text":"Okay."])
        t.line.emit(["type":"response.completed","response":["id":"w"]]); try await t.drain()
    } else if order == "answered" || order.hasSuffix(", answered") { try await b.reply() }
    // The model already has "Wait": it is in the picture sent as soon as the card closed.
    #expect(b.told("Wait"))
    try await t.say("Send it"," again."); t.delegate("d"); try await t.look("d")
    let first = try await b.send("repeat")
    #expect(first,"first proposal of \(order) WHY \(b.reasons())")
    #expect(b.posts == 1 && b.panel.cards.last?.seconds == 5 && b.panel.cards.last?.text.contains("Tab") == false)
    try await b.look(); try await b.offeredAgain()
    await b.end()
}

@MainActor private enum Served { static func looked(_ b: Bench,_ call: String) -> Bool {      // The model got a picture back, so this response had rights.
    b.t.lines.flatMap(\.sent).contains { event in
        guard let item = event["item"] as? Object, item["call_id"] as? String == call, let output = item["output"] as? [Object] else { return false }
        return output.contains { $0["type"] as? String == "input_image" }
    }
} }

// Words after a cancelled card while the service is still busy with an older response.
@MainActor @Test(arguments:["endsLate","neverEnds","speaksLate","actsLate","lateDelegation","delegationThenOldEnds"],[false,true])
func wordsBehindAnOldResponseAreAskedOnce(route: String,key: Bool) async throws {
    let b = Bench(key:key), t = b.t
    try await b.start()
    // The proposal's own response stays open after its call.
    let frame = "f_\(t.line.frames)"
    b.w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:b.w.screen))
    let command: Object = key ? ["do":"key","chord":"return"] : ["do":"click","x":60,"y":30]
    let packet: Object = ["frame_id":frame,"commands":[command],"effect":"external","send":["kind":"message","authority":"ordinary","window_only":false,"recipient":"Robin","body":"Hello"] as Object]
    t.created("old")
    t.line.emit(["type":"response.output_item.done","response_id":"old","item":["type":"function_call","name":"act","call_id":"oldcall",
                 "arguments":String(decoding:try JSONSerialization.data(withJSONObject:packet),as:UTF8.self)]])
    try await t.until("card") { b.panel.cards.count == 1 }
    await b.pass(1100)
    let mark = b.requests
    try await b.cancel("Tell them hello Bob instead.")
    await b.silence()
    func end() async throws { t.line.emit(["type":"response.completed","response":["id":"old"]]); try await t.drain() }
    if route == "speaksLate" {
        t.line.emit(["type":"response.output_text.delta","response_id":"old","delta":"I am sending it."])
        t.line.emit(["type":"response.output_text.done","response_id":"old","text":"I am sending it."]); try await end()
    }
    if route == "actsLate" {
        t.line.emit(["type":"response.output_item.done","response_id":"old","item":["type":"function_call","name":"look","arguments":"{}","call_id":"oldlook"]]); try await end()
    }
    if route == "delegationThenOldEnds" { await b.pass(500); t.delegate("d"); try await t.drain(); try await end(); try await t.look("d") }
    await b.pass(8000)
    if route == "endsLate" { try await end(); await b.pass(8000) }
    // The card's result has the words and brings one request. A later call of the open response, or of Live's own
    // delegation, is answered with a picture and brings one more.
    #expect(b.requests-mark == (["actsLate","delegationThenOldEnds"].contains(route) ? 2 : 1),"asked \(b.requests-mark)")
    #expect(b.told("hello Bob"))
    if route == "actsLate" { #expect(Served.looked(b,"oldlook")) }
    if route == "delegationThenOldEnds" { #expect(Served.looked(b,"d")); await b.end(); return }
    // The service answers the create. A delegation for the same words may also begin.
    if route == "lateDelegation" { t.delegate("d"); try await t.drain() }
    try await t.look("new")
    #expect(Served.looked(b,"new"))
    let answers = t.answers.count
    try await b.reply("Done.")
    if route == "lateDelegation" {
        t.created("d"); t.line.emit(["type":"response.output_text.done","response_id":"d","text":"Done."])
        t.line.emit(["type":"response.completed","response":["id":"d"]]); try await t.drain()
    }
    await b.pass(30_000)
    // Live delegated the same words as well, so its response answers too.
    #expect(t.answers.count == answers+(route == "lateDelegation" ? 2 : 1),"answered \(t.answers.count-answers)")
    #expect(b.posts == 0 && b.app.busy)
    await b.end()
}

// Words wait through a takeover and Live hands them over in the same moment.
@MainActor @Test(arguments:["beforePause","whilePaused","beganWhilePaused","afterResume","afterResumeBeforeItsWords"],[false,true])
func aTakeoverAndADelegationMeet(route: String,key: Bool) async throws {
    let b = Bench(key:key), t = b.t
    try await b.start()
    _ = try await b.send { await b.pass(1100); try await b.cancel("Wait") }
    await b.pass(250)
    let mark = b.requests
    if route != "afterResumeBeforeItsWords" { try await t.say("Tell them hello Bob.") }
    if route == "beforePause" { t.delegate("d"); try await t.drain() }
    _ = try t.brain.pause()
    await b.pass(200)
    if route == "whilePaused" || route == "beganWhilePaused" { t.delegate("d"); try await t.drain() }
    if route == "beganWhilePaused" { t.created("d"); try await t.drain() }
    await b.pass(200)
    t.brain.resume()
    if route.hasPrefix("afterResume") { t.delegate("d") }
    try await t.brain.reassess()
    if route == "afterResumeBeforeItsWords" { try await t.say("Tell them hello Bob.") }
    await b.pass(300)
    // The service lets "d" run on, unless Tandem cancelled it and it obeys.
    if route != "beganWhilePaused" { t.created("d") }
    t.line.emit(["type":"response.output_item.done","response_id":"d","item":["type":"function_call","name":"look","arguments":"{}","call_id":"dlook"]])
    t.line.emit(["type":"response.completed","response":["id":"d"]])
    try await t.drain()
    await b.pass(9000)
    // One create follows the picture that "d" got. Any other create is another request for the same words.
    let direct = Served.looked(b,"dlook"), creates = b.requests-mark
    #expect(creates >= 1)
    print("REPORT meet \(route) key=\(key) direct=\(direct) creates=\(creates)")
    // Words after the recheck went out bring no second request. The response that begins next has them from the service.
    #expect(b.told("hello Bob") || route == "afterResumeBeforeItsWords")
    // The service answers every open create, an older one first. One of them must have rights.
    var round = 0
    while !direct, !Served.looked(b,"new\(round)"), t.line.owed > 0 { round += 1; try await t.look("new\(round)") }
    #expect(direct || Served.looked(b,"new\(round)"),"creates=\(creates)")
    // The new message goes out on its first proposal. Offered again, it is a card of its own.
    b.w.box.body = "Hello Bob"
    #expect(try await b.send(),"WHY \(b.reasons())")
    #expect(b.posts == 1,"sent \(b.posts) WHY \(b.reasons())")
    try await b.look(); try await b.offeredAgain("message")
    #expect(b.app.busy)
    await b.end()
}

// Later words while a cancelled response never ends. This is the case freeForHandoff changed.
@MainActor @Test(arguments:["none","delegatedBefore","delegatedAfter","oldActs","oldSpeaks"],["unannounced click","announced click","announced return"])
func laterWordsBehindAResponseThatNeverEnds(route: String,place: String) async throws {
    let key = place.hasSuffix("return"), announced = place.hasPrefix("announced")
    let b = Bench(key:key), t = b.t
    try await b.start()
    let frame = "f_\(t.line.frames)"
    b.w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:b.w.screen))
    let command: Object = key ? ["do":"key","chord":"return"] : ["do":"click","x":60,"y":30]
    let packet: Object = ["frame_id":frame,"commands":[command],"effect":"external","send":["kind":"message","authority":"ordinary","window_only":false,"recipient":"Robin","body":"Hello"] as Object]
    if announced { try await t.say("Send Robin hello."); t.delegate("old"); try await t.drain() }
    t.created("old")
    t.line.emit(["type":"response.output_item.done","response_id":"old","item":["type":"function_call","name":"act","call_id":"oldcall",
                 "arguments":String(decoding:try JSONSerialization.data(withJSONObject:packet),as:UTF8.self)]])
    try await t.until("card") { b.panel.cards.count == 1 }
    await b.pass(1100)
    try await b.cancel("Wait"); await b.silence()
    await b.pass(6500); try await b.reply("Waiting.")
    let mark = b.requests, answers = t.answers.count
    try await t.say("Tell them hello Bob.")
    if route == "delegatedBefore" { t.delegate("d"); try await t.drain() }
    await b.pass(9000)
    #expect(b.requests-mark == (route == "delegatedBefore" ? 0 : 1),"asked \(b.requests-mark)")
    #expect(b.told("hello Bob") || route == "delegatedBefore")
    if route == "oldActs" { t.line.emit(["type":"response.output_item.done","response_id":"old","item":["type":"function_call","name":"look","arguments":"{}","call_id":"oldlook"]]); try await t.drain()
        // Escape ended the card. Words end no response, so this one still gets its picture. It sent nothing.
        #expect(Served.looked(b,"oldlook") && b.posts == 0) }
    if route == "oldSpeaks" { t.line.emit(["type":"response.output_text.done","response_id":"old","text":"Sent."]); try await t.drain(); #expect(t.answers.count == answers) }
    if route == "delegatedAfter" { t.delegate("d"); try await t.drain(); try await t.look("d") }
    else if route == "delegatedBefore" { try await t.look("d"); #expect(Served.looked(b,"d")) }
    if route != "delegatedBefore" { try await t.look("new"); #expect(Served.looked(b,"new") || route == "delegatedAfter" && Served.looked(b,"d")) }
    b.w.box.body = "Hello Bob"
    #expect(try await b.send(),"WHY \(b.reasons())")
    #expect(b.posts == 1,"sent \(b.posts) WHY \(b.reasons())")
    try await b.look(); try await b.offeredAgain("message")
    await b.end()
}

// A payment card stays open for a minute after the words that led to it. Nobody answers, then No.
@MainActor @Test(arguments:["silent","fragment"],[false,true])
func anUnansweredPaymentCardAsksNothingNew(route: String,key: Bool) async throws {
    let b = Bench(key:key), t = b.t
    try await b.start()
    _ = try await b.send { await b.pass(1100); try await b.cancel("Wait") }
    await b.pass(300)
    try await t.say("Pay the bill"); t.delegate("d"); try await t.look("d")
    let frame = "f_\(t.line.frames)"
    b.w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:b.w.screen))
    let command: Object = key ? ["do":"key","chord":"return"] : ["do":"click","x":80,"y":30]
    let json = String(decoding:try JSONSerialization.data(withJSONObject:["frame_id":frame,"commands":[command],"effect":"payment"] as Object),as:UTF8.self)
    let mark = b.requests
    let job = Task { @MainActor in try? await t.plain("pay",arguments:json) }
    for _ in 0..<6000 where !b.app.decision.pending { await Task.yield() }
    #expect(b.app.decision.pending)
    if route == "fragment" { try await t.say(" please") }
    var held = 0; while b.app.decision.pending && held < 55 { await b.pass(1000); held += 1 }
    print("REPORT payment card open for \(held) s")
    b.app.bubble.choose(false)
    await job.value
    await b.pass(9000)
    print("REPORT payment \(route) key=\(key) creates=\(b.requests-mark)")
    #expect(b.requests-mark <= (route == "fragment" ? 2 : 1))
    #expect(b.posts == 0 && b.app.busy)
    let next = b.requests
    try await b.reply("Not paid.")
    try await t.say("What time is it?"); await b.pass(9000)
    #expect(b.requests == next+1,"asked \(b.requests-next)")
    await b.end()
}

// The user says something and then mutes. The words were already spoken.
@MainActor @Test(arguments:["afterCard","afterCardAndTakeover","ordinary","ordinaryDelegated","afterCardDelegated"],[500,1500])
func mutingKeepsTheWordsAlreadySpoken(route: String,after: Int) async throws {
    let b = Bench(key:false), t = b.t
    try await b.start()
    if route.hasPrefix("ordinary") { try await b.reply("Ready.") }
    else { _ = try await b.send { await b.pass(1100); try await b.cancel("Wait") }; await b.pass(6500); try await b.reply() }
    let mark = b.requests
    try await t.say("Tell them hello Bob.")
    if route == "afterCardAndTakeover" { try await b.takeover() }
    await b.pass(after)
    t.loop.setMicrophoneMuted(true)
    if route.hasSuffix("Delegated") { await b.pass(300); t.delegate("d"); try await t.look("d"); #expect(Served.looked(b,"d")) }
    await b.pass(9000)
    print("REPORT mute \(route) after \(after) ms: words asked \(b.requests-mark) times")
    if route.hasSuffix("Delegated") || route == "afterCardAndTakeover" { #expect(b.requests == mark+1) }
    await b.end()
}

// One cancellation, its words cut into packets anywhere, and a model that wrongly offers the message again. Each
// offer opens its own card, each Escape ends one, and nothing goes out until the user asks.
@MainActor @Test(arguments:["No don't send it","No| don't send it","No don't| send it","No| don't| send| it","不|要发","不要发"],["click","return","click hidden"])
func aCancellationAloneNeverBringsItsCardBack(cut: String,place: String) async throws {
    let b = Bench(key:place == "return"), t = b.t
    b.w.box.hidden = place.hasSuffix("hidden")
    try await b.start()
    #expect(try await b.send {
        await b.pass(1100)
        try await b.cancel()
        for part in cut.split(separator:"|") { try await t.say(String(part)) }
    })
    t.delegate("d"); try await t.look("d")
    // Words said while the call was open come with its result. "d" began after the others and has them from the service.
    #expect(b.told(String(cut.split(separator:"|")[0])) && Served.looked(b,"d"))
    for _ in 0..<2 {
        #expect(try await b.send("repeat") { await b.pass(1000); try await b.cancel() },"WHY \(b.reasons())")
        try await b.look()
    }
    #expect(b.panel.cards.count == 3 && b.posts == 0,"cards \(b.panel.cards.count) posts \(b.posts)")
    try await b.reply("Not sent.")
    try await b.asksAgainAndGetsIt()
    await b.end()
}

// Escape, then the stop and the request in one breath. Any cut costs the same: one card, one send.
@MainActor @Test(arguments:["Stop. Send it now","Stop.| Send it now","Stop. Send| it| now"],[false,true])
func aStopAndANewRequestInOneBreath(cut: String,key: Bool) async throws {
    let b = Bench(key:key), t = b.t
    try await b.start()
    #expect(try await b.send { await b.pass(1100); try await b.cancel(); for part in cut.split(separator:"|") { try await t.say(String(part)) } })
    #expect(b.posts == 0)
    t.delegate("d"); try await t.look("d")
    let first = try await b.send("repeat")
    #expect(first && b.panel.cards.count == 2,"WHY \(b.reasons())")
    #expect(b.posts == 1)
    await b.end()
}

// A response began, and then the user says or types more. Words do not end it: its send opens the card, silence sends
// it once, and the words come with the result. Typed text does end it, and nothing goes out.
@MainActor @Test(arguments:["words","typed","wordsAfterItsCard"],[false,true])
func aClaimWithoutTheNewestWordsSendsNothing(route: String,key: Bool) async throws {
    let b = Bench(key:key), t = b.t
    try await b.start()
    _ = try await b.send { await b.pass(1100); try await b.cancel("Wait") }
    t.delegate("w"); try await t.look("w"); try await b.reply("Waiting.")
    let frame = "f_\(t.line.frames)", cards = b.panel.cards.count
    b.w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:b.w.screen))
    let command: Object = key ? ["do":"key","chord":"return"] : ["do":"click","x":60,"y":30]
    let packet: Object = ["frame_id":frame,"commands":[command],"effect":"external","send":["kind":"repeat","authority":"ordinary","window_only":false,"recipient":"Robin","body":"Hello"] as Object]
    func act() throws { t.line.emit(["type":"response.output_item.done","response_id":"r","item":["type":"function_call","name":"act","call_id":"rcall",
        "arguments":String(decoding:try JSONSerialization.data(withJSONObject:packet),as:UTF8.self)]]) }
    try await t.say("What time"); t.delegate("r"); t.created("r"); try await t.drain()
    if route == "wordsAfterItsCard" { try act(); await b.pass(300) }
    if route == "typed" { try await t.loop.submit("Never send it.") } else { try await t.say(" is it, and never send that.") }
    if route != "wordsAfterItsCard" { try act() }
    await b.pass(300); await b.silence(); await b.pass(7000)
    let sent = route == "typed" ? 0 : 1
    #expect(b.posts == sent && b.panel.cards.count == cards+sent,"posts \(b.posts) cards \(b.panel.cards.count-cards)")
    #expect(b.told("never send that") == (sent == 1))
    await b.end()
}

// Two stopped messages. The user asks for one of them, then for the other.
@MainActor @Test(arguments:["newer","older"],[false,true])
func twoStoppedMessagesComeBackOneAtATime(which: String,key: Bool) async throws {
    let b = Bench(key:key), t = b.t
    try await b.start()
    _ = try await b.send { await b.pass(1100); try await b.cancel("Wait") }
    t.delegate("w"); try await t.look("w"); try await b.reply("Waiting.")
    try await t.loop.submit("Tell them good night."); b.w.box.body = "Good night"; try await b.look()
    #expect(try await b.send { await b.pass(1100); try await b.cancel("Wait") },"WHY \(b.reasons())")
    t.delegate("x"); try await t.look("x"); try await b.reply("Waiting.")
    let bodies = which == "newer" ? ["Good night","Hello"] : ["Hello","Good night"]
    b.w.box.body = bodies[0]
    try await b.asksAgainAndGetsIt()
    b.w.box.body = bodies[1]      // The model goes on to the other one by itself. The user ends that card.
    try await b.look()
    #expect(try await b.send { await b.pass(1000); try await b.cancel() },"WHY \(b.reasons())")
    #expect(b.posts == 1 && b.panel.cards.last?.text.contains("already posted") == false)
    try await b.reply("Sent.")
    try await b.asksAgainAndGetsIt()
    #expect(b.w.box.posts.map { $0[1] } == bodies)
    await b.end()
}

// After a stop, a different message is ordinary work. Counts what it costs.
@MainActor @Test(arguments:["readable","hidden"],["body click","body return","recipient click","recipient return","both click","both return"])
func aDifferentMessageAfterAStopGoesOut(draft: String,change: String) async throws {
    let b = Bench(key:change.hasSuffix("return")), t = b.t
    b.w.box.hidden = draft == "hidden"
    try await b.start()
    _ = try await b.send { await b.pass(1100); try await b.cancel("Wait") }
    t.delegate("w"); try await t.look("w"); try await b.reply("Waiting.")
    if !change.hasPrefix("recipient") { b.w.box.body = "Good night" }
    if !change.hasPrefix("body") { b.w.box.to = "Sam" }
    try await t.loop.submit("Send this new one."); try await b.look()
    let opened = try await b.send()
    #expect(opened && b.posts == 1,"WHY \(b.reasons())")
    await b.end()
}

// The user, or the model, calls the same person by another name after a stop.
@MainActor @Test(arguments:["Rob","Robin Lee","robin@example.com","my sister"],["stopped","never stopped","stopped hidden","never stopped hidden"])
func anotherNameForTheSamePerson(name: String,state: String) async throws {
    let b = Bench(key:false), t = b.t
    b.w.box.hidden = state.hasSuffix("hidden")
    try await b.start()
    if state.hasPrefix("stopped") {
        _ = try await b.send { await b.pass(1100); try await b.cancel("Wait") }
        t.delegate("w"); try await t.look("w"); try await b.reply("Waiting.")
    }
    try await t.loop.submit("Send it again."); try await b.look()
    let opened = try await b.send(state.hasPrefix("stopped") ? "repeat" : "message",to:name)
    #expect(opened && b.posts == 1,"WHY \(b.reasons())")
    await b.end()
}

// Interruption, takeover, words, reconnect, repeat.
@MainActor @Test(arguments:["drop","answered","takeover in the gap","no takeover","delegated"],["readable click","readable return","hidden click","hidden return"])
func aRequestJustBeforeADropGetsItsCard(route: String,place: String) async throws {
    let b = Bench(key:place.hasSuffix("return")), t = b.t
    b.w.box.hidden = place.hasPrefix("hidden")
    try await b.start()
    _ = try await b.send { await b.pass(1100); try await b.cancel("Wait") }
    await b.pass(300)
    if route == "delegated" { t.delegate("w"); try await t.look("w") } else if route != "no takeover" { try await b.takeover() }
    await b.pass(4000)
    if route == "answered" { try await b.reply("Waiting.") }
    let mark = b.requests
    try await t.say("Send it"," again.")
    if route == "takeover in the gap" { try await b.takeover() }
    await b.pass(300)
    try await b.reconnect()
    await b.pass(9000)
    #expect(b.requests > mark && b.told("Send it again."),"the words got no request")
    try await b.look()
    let first = try await b.send("repeat",body:false)
    #expect(first,"first proposal of \(route) WHY \(b.reasons())")
    #expect(b.posts == 1 && b.panel.cards.last?.seconds == 5)
    try await b.look(); try await b.offeredAgain(body:false)
    await b.end()
}

// A request that no answer has ended when the connection goes. The new connection asks for it once, by itself.
@MainActor @Test(arguments:["before any response","begun","after its look"],["drop","renewal"])
func aTypedRequestIsAskedAgainAfterALoss(when: String,loss: String) async throws { try await askedOnceAfterALoss(when,loss,typed:true) }
@MainActor @Test(arguments:["before any response","begun","after its look"],["drop","renewal"])
func aSpokenRequestIsAskedAgainAfterALoss(when: String,loss: String) async throws { try await askedOnceAfterALoss(when,loss,typed:false) }

@MainActor private func askedOnceAfterALoss(_ when: String,_ loss: String,typed: Bool) async throws {
    let b = Bench(key:false), t = b.t, words = "Open the calendar."
    try await b.start()
    try await b.reply("Ready.")
    if typed { try await t.loop.submit(words) } else { try await t.say(words); t.delegate("r"); try await t.drain() }
    if when == "begun" { t.created("r"); try await t.drain() }
    if when == "after its look" { try await t.look("r"); #expect(Served.looked(b,"r")) }
    try await b.lose(loss)
    await b.pass(12_000)
    #expect(t.line.creates == 1,"\(t.line.creates) requests on the new connection")
    #expect(b.toldNow(words) == 1 && t.line.frames > 0 && t.line.executed.isEmpty,"\(b.toldNow(words)) times")
    // The first reply in text only brings the one reminder after a loss. The next one ends the request, and another loss
    // brings no question.
    try await b.reply("It is open.")
    #expect(t.line.creates == 2 && b.toldNow(LiveBrain.reminderNote + words) == 1)
    try await b.reply("It is open.")
    try await b.lose(loss)
    await b.pass(12_000)
    #expect(t.line.creates == 0 && b.app.busy)
    await b.end()
}

// What else happened around the loss. The new connection brings exactly one question, or none.
@MainActor @Test(arguments:["failures in a row","two drops","gone as it starts","words too","not sent yet","refused, then asked",
                            "answered","stopped","refused","hands on the Mac"],[false,true])
func anOpenRequestBringsOneQuestionAfterALoss(route: String,key: Bool) async throws {
    let b = Bench(key:key), t = b.t, words = "Open the calendar."
    try await b.start()
    var expected = 1, held = false, typing: Task<Void,Never>?
    if route.hasPrefix("refused") {
        #expect(try await b.send { await b.pass(1000); b.app.bubble.choose(false) })
        if route == "refused" { expected = 0 }
    } else { try await b.reply("Ready.") }
    if route == "not sent yet" {
        held = true
        t.settle = { try await t.until("release") { !held }; return true }
        typing = Task { @MainActor in _ = try? await t.loop.submit(words) }
        try await t.drain()
    } else if route == "hands on the Mac" {     // Typed in the app, so it knows that it is working.
        let before = t.line.creates
        b.app.bubble.enter(words)
        try await t.until("request") { t.line.creates == before + 1 }
    } else if route != "refused" { try await t.loop.submit(words) }
    switch route {
    case "words too": try await t.look("a"); try await t.say("And the clock.")
    case "answered": try await b.reply("It is open."); expected = 0
    case "stopped": try t.brain.stopTask(); expected = 0
    case "hands on the Mac":        // The app resumes by itself when they are still.
        for (kind,time) in [(ObservedInput.Kind.mouseDown,1.0),(.mouseUp,1.1)] { t.reviewExecutor.observe(.init(kind:kind,time:time,x:5,y:5)) }
        #expect(throws:InputFailure.interrupted) { try t.loop.checkInput() }
        #expect(t.loop.paused)
    default: break
    }
    if route == "failures in a row" || route == "gone as it starts" {
        for _ in 0..<2 {
            let count = t.lines.count
            if count > 1, route == "gone as it starts" { t.line.emit(["type":"session.started"]) }
            t.line.close()
            try await t.until("gap") { t.log.count("connection_ended") == count }
            t.clock.advance(.seconds(10))
            try await t.until("connection") { t.lines.count == count+1 }
        }
        t.line.emit(["type":"session.started"])
        try await t.until("first frame") { t.line.frames > 0 }
        try await t.drain()
    } else if route == "hands on the Mac" {
        let count = t.lines.count
        t.line.close()
        try await t.until("gap") { t.log.count("connection_ended") == count }
        t.clock.advance(.seconds(count))
        try await t.until("connection") { t.lines.count == count+1 }
        t.line.emit(["type":"session.started"]); try await t.drain()
        #expect(t.line.creates == 0 && t.loop.paused,"it asked while the user had the Mac")
    } else {
        let mark = t.lines.count
        t.line.close()
        try await t.until("gap") { t.log.count("connection_ended") == mark }
        held = false
        t.clock.advance(.seconds(mark))
        try await t.until("connection") { t.lines.count == mark+1 }
        t.line.emit(["type":"session.started"])
        try await t.until("first frame") { t.line.frames > 0 }
        try await t.drain()
    }
    await typing?.value
    if route == "hands on the Mac" { await b.pass(12_000); #expect(!t.loop.paused && t.line.creates == 1); try await b.lose("drop") }     // Also after its recheck.
    if route == "two drops" { try await t.drain(); #expect(t.line.creates == 1); try await b.lose("drop") }
    await b.pass(12_000)
    #expect(t.line.creates == expected,"\(t.line.creates) requests on the new connection")
    if expected == 1 { #expect(b.toldNow(words) >= 1) }
    if route == "words too" { #expect(b.toldNow("And the clock.") >= 1) }
    #expect(b.posts == 0 && b.panel.cards.count == (route.hasPrefix("refused") ? 1 : 0) && t.line.executed.isEmpty)
    if expected == 1 { try await b.reply("It is open.") }
    #expect(b.app.busy)
    await b.end()
}

// The voice says something while the work runs. Only a finished response closes the request, so a loss brings one question.
@MainActor @Test(arguments:["delegation first","words first"],["before its look","after its look"])
func aVoiceReplyDoesNotCloseARequest(order: String,when: String) async throws {
    let b = Bench(key:false), t = b.t, words = "Open the calendar."
    try await b.start()
    try await b.reply("Ready.")
    if order == "delegation first" { t.delegate("r"); try await t.say(words) } else { try await t.say(words); t.delegate("r"); try await t.drain() }
    if when == "before its look" { try await t.voice("Let me look.") }
    try await t.look("r")
    if when == "after its look" { try await t.voice("It is loading.") }
    #expect(Served.looked(b,"r"))
    try await b.lose("drop")
    await b.pass(12_000)
    #expect(t.line.creates == 1,"\(t.line.creates) requests on the new connection")
    #expect(b.toldNow(words) >= 1)
    try await b.reply("It is open.")
    try await b.reply("It is open.")        // To the one reminder after the loss.
    try await b.lose("drop")
    await b.pass(12_000)
    #expect(t.line.creates == 0)
    await b.end()
}

// A response that finished and said nothing closes the request too, typed or spoken. A loss brings no question.
@MainActor @Test(arguments:["typed","spoken"],["drop","renewal"])
func aSilentEndingClosesARequest(source: String,loss: String) async throws {
    let b = Bench(key:false), t = b.t, words = "Open the calendar."
    try await b.start()
    try await b.reply("Ready.")
    if source == "typed" { try await t.loop.submit(words) } else { try await t.say(words); t.delegate("r"); try await t.drain() }
    try await t.look("r")
    t.created("end"); t.line.emit(["type":"response.completed","response":["id":"end"]]); try await t.drain()
    await b.pass(12_000)
    try await b.lose(loss)
    await b.pass(12_000)
    #expect(t.line.creates == 0,"\(t.line.creates) requests on the new connection")
    #expect(b.app.busy)
    await b.end()
}

// After the silence something opens a request again: the recheck that follows a touch, or new words that Live
// delegates itself. Then a loss brings one question.
@MainActor @Test(arguments:["a touch","new words"]) func workAfterASilentEndingSurvivesALoss(then next: String) async throws {
    let b = Bench(key:false), t = b.t
    try await b.start()
    try await b.reply("Ready.")
    let before = t.line.creates
    b.app.bubble.enter("Open the calendar.")
    try await t.until("request") { t.line.creates == before + 1 }
    t.created("end"); t.line.emit(["type":"response.completed","response":["id":"end"]]); try await t.drain()
    let asked = t.line.creates
    if next == "a touch" {
        for (kind,time) in [(ObservedInput.Kind.mouseDown,1.0),(.mouseUp,1.1)] { t.reviewExecutor.observe(.init(kind:kind,time:time,x:5,y:5)) }
        #expect(throws:InputFailure.interrupted) { try t.loop.checkInput() }
        await b.pass(5000)
        #expect(!t.loop.paused && t.line.creates == asked + 1,"no recheck")
    } else {
        try await t.say("And the clock."); t.delegate("r"); try await t.look("r")
    }
    try await b.lose("drop")
    await b.pass(12_000)
    #expect(t.line.creates == 1,"\(t.line.creates) requests on the new connection")
    try await b.reply("It is open.")
    await b.end()
}

// A watch check is already queued when the connection returns with a request open. The request is asked about once and
// the check waits for its answer.
@MainActor @Test func aQueuedWatchCheckWaitsForTheOpenRequest() async throws {
    let b = Bench(key:false), t = b.t
    var wakes: Int { t.log.count("watch_wake") }
    try await b.start()
    try await t.loop.submit("Watch for READY")
    _ = t.loop.board.handle(["op":"create","goal":"Watch for READY"],turn:.user,request:1)
    _ = t.loop.board.handle(["op":"wait","condition":"READY","id":"t1"],turn:.user,request:1)
    try await b.reply("Watching.")
    try await t.loop.submit("Open the calendar.")
    await t.loop.pump(changed:true,now:t.clock.now)
    #expect(wakes == 0)
    let shown = t.loop.onGap
    var queued = 0
    t.loop.onGap = { gone in
        shown?(gone)
        if !gone { queued += 1; Task { @MainActor in await t.loop.pump(changed:false,now:t.clock.now) } }
    }
    try await b.lose("drop")
    await b.pass(1000)
    #expect(queued == 1 && t.line.creates == 1 && wakes == 0,"\(t.line.creates) requests, \(wakes) checks")
    try await b.reply("It is open.")
    await t.loop.pump(changed:false,now:t.clock.now)
    #expect(wakes == 0 && t.line.creates == 2)          // One reminder after the loss. The check waits for that reply too.
    try await b.reply("It is open.")
    await t.loop.pump(changed:false,now:t.clock.now)
    try await t.drain()
    #expect(wakes == 1 && t.line.creates == 3)
    await b.end()
}

// The connection goes while the card is open. The card does not come back by itself. The model is asked once, knows that
// nothing ran, and its next proposal gets one new card.
@MainActor @Test(arguments:["drop","renewal"],[false,true])
func anOpenCardDoesNotComeBackAfterALoss(loss: String,key: Bool) async throws {
    let b = Bench(key:key), t = b.t
    try await b.start()
    let opened = try await b.send { await b.pass(1000); try await b.lose(loss) }
    #expect(opened)
    await b.pass(12_000)
    #expect(b.panel.cards.count == 1 && b.posts == 0 && !b.app.decision.pending)
    #expect(t.line.creates == 1,"\(t.line.creates) requests on the new connection")
    #expect(t.line.messages.last?.contains("The action did not run.") == true,"\(t.line.messages)")
    try await b.look()
    #expect(try await b.send(),"WHY \(b.reasons())")
    #expect(b.panel.cards.count == 2 && b.posts == 1)
    await b.end()
}

// The send was posted and the connection went before its result. Tandem posts nothing again. The model is asked once and told
// that it ran and that the result may be missing. Whether to send again is the model's proposal and the user's card.
@MainActor @Test(arguments:[false,true]) func aPostedSendWithNoResultIsNeverRepeated(key: Bool) async throws {
    let b = Bench(key:key), t = b.t
    try await b.start()
    b.lose = true
    #expect(try await b.send())
    #expect(b.posts == 1)
    try await t.until("gap") { t.log.count("connection_ended") == 1 }
    t.clock.advance(.seconds(1))
    try await t.until("connection") { t.lines.count == 2 }
    t.line.emit(["type":"session.started"])
    try await t.until("first frame") { t.line.frames > 0 }
    try await t.drain()
    await b.pass(12_000)
    #expect(t.line.creates == 1,"\(t.line.creates) requests on the new connection")
    #expect(b.toldNow("Ran on this Mac before the connection ended; you may not have received the result:") == 1)
    #expect(b.toldNow("Send Robin: Hello") >= 1)
    #expect(b.posts == 1 && b.panel.cards.count == 1 && t.line.executed.isEmpty)
    try await b.look(); try await b.offeredAgain()
    await b.end()
}

// "Send it." has run and the connection goes before the closing answer. The new connection asks once and says in the
// same text what ran and what is known of its result. Nothing is posted again and no card comes back.
@MainActor @Test(arguments:["delivered","lost on the way","cut off"],[false,true])
func aSendThatRanBeforeALossIsAskedAboutOnce(result: String,key: Bool) async throws {
    let b = Bench(key:key), t = b.t
    try await b.start()
    try await b.reply("Ready.")
    try await t.say("Send it."); t.delegate("s"); try await t.look("s")
    switch result {
    case "lost on the way": b.lose = true
    case "cut off": b.cutOff = true
    default: break
    }
    #expect(try await b.send(),"WHY \(b.reasons())")
    #expect(b.posts == 1)
    if result == "delivered" { try await b.lose("drop") } else {
        try await t.until("gap") { t.log.count("connection_ended") == 1 }
        t.clock.advance(.seconds(1))
        try await t.until("connection") { t.lines.count == 2 }
        t.line.emit(["type":"session.started"])
        try await t.until("first frame") { t.line.frames > 0 }
        try await t.drain()
    }
    await b.pass(12_000)
    #expect(t.line.creates == 1,"\(t.line.creates) requests on the new connection")
    let asked = try #require(t.line.messages.last)
    #expect(asked.contains("The request is still open. Actions for it, by result:"),"\(asked)")
    #expect(asked.contains(result == "cut off" ? "its outcome is unknown" : "succeeded") && !asked.contains("did not run"),"\(asked)")
    #expect(b.posts == 1 && b.panel.cards.count == 1 && !b.app.decision.pending && t.line.executed.isEmpty)
    try await b.reply("It was sent.")
    #expect(t.line.creates == 2 && b.toldNow(LiveBrain.reminderNote) == 1)
    try await b.reply("It was sent.")
    try await b.lose("drop")
    await b.pass(12_000)
    #expect(t.line.creates == 0 && b.posts == 1 && b.panel.cards.count == 1)
    await b.end()
}

// After a stop the user asks again. A response that begins after the words has them from the service. The one that
// was already open ("begun none") needs them from Tandem, with the result of its next call. Either way the first look
// is enough, and the send gets its card with the user saying nothing more.
// WORD RULE: case "unanswered early" is red until a response that begins after the words keeps its rights.
@MainActor @Test(arguments:["unanswered none","unanswered before","unanswered early","unanswered after","begun none","begun before","begun early","begun after","answered none","answered before","answered early","answered after","takeover none","takeover before","takeover early","takeover after"],["click","return","hidden click"])
func lostFirstLook(order: String,place: String) async throws {
    let b = Bench(key:place == "return"), t = b.t, state = String(order.split(separator:" ")[0]), delegation = String(order.split(separator:" ")[1])
    b.w.box.hidden = place.hasPrefix("hidden")
    try await b.start()
    _ = try await b.send { await b.pass(1100); try await b.cancel("Stop") }
    if state == "takeover" { await b.pass(300); try await b.takeover() }
    await b.pass(3000)
    if state == "begun" { t.created("r"); try await t.drain() }
    if state == "answered" || state == "takeover" { try await b.reply("Okay.") }
    await b.pass(500)
    if delegation == "early" { t.delegate("d") }
    try await t.say("Send it")
    if delegation == "before" { t.delegate("d") }
    try await t.say(" again.")
    if delegation == "after" { await b.pass(500); t.delegate("d") }
    if delegation == "none" { await b.pass(5000) }
    try await t.drain()
    let words = "Send it again."
    // One look, one proposal. The driver never begins a second response to help.
    let id = delegation == "none" ? "m" : "d", cards = b.panel.cards.count
    if order == "begun none" {       // The open response makes its call now. It does not begin again.
        t.line.emit(["type":"response.output_item.done","response_id":"r","item":["type":"function_call","name":"look","arguments":"{}","call_id":id]])
        t.line.emit(["type":"response.completed","response":["id":"r"]]); try await t.drain()
        #expect(b.told(words) || b.told("Send it") && b.told("again."),"the open response never got the words")
    } else { try await t.look(id) }
    try #require(Served.looked(b,id),"the first look was lost")
    let opened = try await b.send("repeat")
    #expect(opened && b.panel.cards.count == cards + 1 && b.posts == 1,"WHY \(b.reasons())")
    try await b.look(); try await b.offeredAgain()
    await b.end()
}

// Live hands over "No", something happens, then the rest of the refusal arrives and the model offers the message
// anyway. In every order the model has all of the words, the offer is one card, and the user's Escape ends it.
@MainActor @Test(arguments:["model looks between","model answers between","recovery sent between","takeover between","drop between"],[false,true])
func aRefusalCutByAnEvent(event: String,key: Bool) async throws {
    let b = Bench(key:key), t = b.t
    try await b.start()
    _ = try await b.send { await b.pass(1100); try await b.cancel("No") }
    switch event {
    case "model looks between": t.delegate("d"); try await t.look("d")
    case "model answers between": t.delegate("d"); try await b.reply("Okay.")
    case "recovery sent between": await b.pass(2600)
    case "takeover between": try await b.takeover()
    default: try await b.reconnect()
    }
    try await t.say(" don't send it"); t.delegate("e"); try await t.look("e")
    // "No" came with the card's result. "e" began after the rest and has it from the service.
    #expect(b.told("No") && Served.looked(b,"e"))
    #expect(try await b.send("repeat") { await b.pass(1000); try await b.cancel() },"WHY \(b.reasons())")
    #expect(b.posts == 0 && b.panel.cards.count == 2 && b.panel.cards.last?.seconds == 5 && b.app.busy)
    await b.end()
}
