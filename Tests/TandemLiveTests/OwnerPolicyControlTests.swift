import Foundation
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// What must keep holding: a to e in the owner's list, one press for each card, and no post by Tandem itself.

@MainActor @Test(arguments:PolicyBench.Stop.allCases.filter { $0 != .sound },PolicyBench.Break.allCases)
func tandemNeverPostsByItself(stop: PolicyBench.Stop,how: PolicyBench.Break) async throws {
    let b = PolicyBench()
    try await b.start(); try await b.look()
    b.world.body = "Hello"
    #expect(try await b.send(key:stop != .typed) { await b.pass(1300); try await b.stop(stop) })
    await b.pass(20_000)
    try? await b.reply("Stopped.")
    try await b.renew(how)
    await b.pass(90_000)
    #expect(b.posts == 0 && b.cards == 1 && !b.app.decision.pending)
    await b.end()
}

// b. Typed words are new steering: what the model proposed before it had them opens nothing, what it proposes after
// does. Spoken words change nothing: the same proposals run, each after its own five seconds.
@MainActor @Test(arguments:["next call of the same response","response begun during the card","words before any card","words between two calls"],
                 ["typed","spoken","spoken in pieces"])
func aProposalOlderThanTheWordsOpensNothing(order: String,how: String) async throws {
    let b = PolicyBench(), t = b.t, typed = how == "typed"
    func words() async throws {
        if typed { b.app.bubble.send("Wait, don't"); for _ in 0..<200 { await Task.yield() }; try await t.drain() }
        else { for word in how == "spoken" ? [" Wait, don't."] : [" Es","pera."] { try await t.say(word) } }
    }
    try await b.start(); try await b.look()
    b.world.body = "Hello"
    var old = "old", frame = t.line.frames, cards = 0
    b.record(frame)
    switch order {
    case "words before any card":
        t.created(old); try await t.drain(); try await words()
    case "words between two calls":
        t.created(old); try await b.act([PolicyBench.click(.field)],response:old); frame = t.line.frames; b.record(frame); try await words()
    default:
        if order.hasPrefix("next") { t.created(old) } else { old = "during" }
        #expect(try await b.send(key:false,response:order.hasPrefix("next") ? old : nil) {
            await b.pass(1300)
            if order.hasPrefix("response") { t.created(old); try await t.drain() }
            try await words()
        })
        cards = 1
        #expect(b.posts == (typed ? 0 : 1),"the open card: \(b.why())")
    }
    let had = b.posts, opened = try await b.send(key:false,response:old,frame:frame)
    if typed { #expect(!opened && b.posts == 0 && b.cards == cards,"\(b.why())") }
    else { #expect(opened && b.posts == had+1 && b.cards == cards+1,"spoken words held a proposal: \(b.why())") }
    t.line.emit(["type":"response.completed","response":["id":old]]); try await t.drain()
    await b.pass(6500); try await b.look()
    #expect(try await b.first("after the words arrived","\(order), \(how)"))
    await b.end()
}

// A response that a takeover or a typed request replaced never acts.
@MainActor @Test(arguments:[PolicyBench.Stop.mouse,.keyboard,.typed],["click","type","send"])
func aDiscardedResponseNeverActs(stop: PolicyBench.Stop,action: String) async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.body = "Hello"
    let frame = t.line.frames
    b.record(frame)
    t.created("old"); try await t.drain()
    if stop == .typed { b.app.bubble.send("Do something else"); await b.pass(500) } else { try await b.stop(stop,words:[" No, something else."]) }
    let opened = switch action {
    case "send": try await b.send(key:false,response:"old",frame:frame)
    case "type": try await b.act([["do":"type","text":" more"]],response:"old",frame:frame)
    default: try await b.act([PolicyBench.click(.other)],response:"old",frame:frame)
    }
    await b.pass(8000)
    #expect(!opened && b.posts == 0 && b.cards == 0 && w.touched.isEmpty && w.body == "Hello")
    await b.end()
}

// A stop at any point of any card posts nothing, whatever the card is for. By voice it is the model's stop call.
@MainActor @Test(arguments:["message","button","payment","deletion"],PolicyBench.Stop.allCases.filter { $0 != .sound })
func aStopDuringAnyCardPostsNothing(card: String,stop: PolicyBench.Stop) async throws {
    for ms in [100,2000,4900] {
        let b = PolicyBench(), w = b.world
        try await b.start(); try await b.look()
        w.body = "Hello"
        w.sendName = ["button":"Join session","payment":"Pay now"][card] ?? "Send"
        try await b.send(key:false,effect:card == "payment" || card == "deletion" ? card : "external",details:card == "message") {
            await b.pass(ms); #expect(b.app.decision.pending); try await b.stop(stop)
            #expect(!b.app.decision.pending,"\(stop.rawValue) at \(ms) ms left the card open")
        }
        #expect(b.posts == 0 && w.touched.isEmpty,"\(ms) ms")
        await b.pass(30_000)
        #expect(b.posts == 0 && w.touched.isEmpty,"\(ms) ms, later")
        await b.end()
    }
}

// The model's stop reaches a waiting card. The act and the stop both say what was cancelled, the model keeps its
// turn, and its corrected send gets a card of its own.
@MainActor @Test(arguments:[100,2000,4900],["message","payment"])
func theModelsStopSaysWhatItCancelled(ms: Int,card: String) async throws {
    for correction in ["same response","later response"] {
        let b = PolicyBench(), w = b.world
        try await b.start(); try await b.look()
        w.body = "Hello at two"
        try await b.send(key:false,effect:card == "payment" ? "payment" : "external",details:card == "message") {
            await b.pass(ms); try await b.t.say(" No, at three.")
            b.t.delegate("fix"); b.t.created("fix"); try await b.modelStop(in:"fix")
        }
        #expect(b.posts == 0)
        #expect(b.replied("act\(b.firstAct)") != nil && !b.results().contains { $0.hasPrefix("succeeded") },"\(b.results())")
        #expect(b.replied()?["status"] as? String == "stopped" && b.cancelled("act\(b.firstAct)") == [0,1],"\(String(describing:b.replied()))")
        w.body = "Hello at three"
        if correction == "later response" { b.t.line.emit(["type":"response.completed","response":["id":"fix"]]); try await b.t.drain(); try await b.look() }
        let had = b.cards
        try await b.send(key:false,response:correction == "same response" ? "fix" : nil)
        #expect(b.posts == 1 && b.cards == had+1 && w.posts.last?.last == "Hello at three","\(correction): \(b.why())")
        await b.end()
    }
}

// Calls that wait behind the running one end with the model's stop. What ran keeps its result.
@MainActor @Test(arguments:["while the first runs","behind a card","after the press"])
func aModelStopAnswersEveryCallItself(when: String) async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.body = "Hello"
    let more = [PolicyBench.click(.more)], long: Object = ["do":"type","text":String(repeating:"a",count:3000)]
    var ids = [String]()
    switch when {
    case "while the first runs":
        w.onTouch = { w.body = ""; w.onText = { w.onText = nil; b.emitStop(words:" Stop.") } }
        ids = try b.queue([[PolicyBench.click(.other),long],more,more],in:"old")
    case "behind a card":
        ids = try b.queue([[PolicyBench.click(.send)],more,more],effects:["external"],in:"old")
        try await b.card(); await b.pass(2000); try await t.say(" Stop."); try await b.modelStop()
    default:
        w.onSend = { b.emitStop(words:" Stop.") }
        ids = try b.queue([[PolicyBench.click(.send)]],effects:["external"],in:"old")
        try await b.card(); await b.pass(5000)
    }
    try? await t.until("every result") { ids.allSatisfy { b.replied($0) != nil } && b.replied() != nil }
    #expect(ids.allSatisfy { b.replied($0) != nil } && b.replied() != nil,"without a result: \(ids.filter { b.replied($0) == nil })")
    await b.pass(20_000)
    let results = ids.map { b.results($0) }
    #expect(w.touched == (when == "while the first runs" ? [.other] : when == "behind a card" ? [] : [.send]),"\(w.touched)")
    switch when {
    case "while the first runs": #expect(results[0].first == "succeeded" && results[0].count == 2 && results[0][1] != "succeeded","\(results)")
        #expect((1..<3000).contains(w.body.count) && b.replied(ids[0])?["posted_characters"] as? Int == w.body.count,"typed \(w.body.count): \(String(describing:b.replied(ids[0])))")
    case "behind a card": #expect(b.posts == 0 && b.cards == 1 && !results[0].contains("succeeded"),"\(results)")
    default: #expect(b.posts == 1 && results[0] == ["succeeded"],"the reply does not say that it ran: \(results)")
    }
    #expect(results.dropFirst().allSatisfy { !$0.contains("succeeded") },"\(results)")
    try await b.look()
    #expect(try await b.step("after the words arrived","click after a stop \(when)",[PolicyBench.click(.other)]) { w.touched.last == .other })
    await b.end()
}

// New words start a new response. What the older one had already asked for still runs, in order. What it asks for
// afterwards does not, and neither does its stop.
@MainActor @Test(arguments:["queued calls","a late call","a late stop"])
func aReplacedResponseKeepsItsAcceptedCalls(what: String) async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.body = "Hello"
    let ids = try b.queue([[PolicyBench.click(.send)],[PolicyBench.click(.other)]],effects:["external"],in:"old",open:what != "queued calls")
    try await b.card(); await b.pass(1300)
    try await t.say(" And then open the notes."); t.delegate("new"); t.created("new"); try await t.drain()
    if what == "a late stop" { b.emitStop(in:"old"); try await t.drain() }
    let late = what == "a late call" ? try b.late([PolicyBench.click(.more)],in:"old") : nil
    try await t.drain()
    #expect(b.app.decision.pending,"the card ended")
    await b.pass(5000)
    let all = ids+[late].compactMap { $0 }
    try? await t.until("every result") { all.allSatisfy { b.replied($0) != nil } }
    #expect(all.allSatisfy { b.replied($0) != nil },"without a result: \(all.filter { b.replied($0) == nil })")
    #expect(b.posts == 1 && w.touched == [.send,.other],"\(w.touched) \(b.why())")
    await b.end()
}

// The connection ends while the user speaks during a card. At most one press, the words arrive, the next send works.
@MainActor @Test(arguments:[PolicyBench.Break.renewal,.drop],["words only","words and the model's stop"])
func theConnectionEndsWhileTheUserSpeaks(how: PolicyBench.Break,what: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start(); try await b.look()
    w.body = "Hello"
    try await b.send(key:false) {
        await b.pass(1300); try await b.t.say(" Say it to Sam as well.")
        if what != "words only" { try await b.modelStop() }
        if how == .drop { b.losing = true; b.t.line.close() }
    }
    if how == .drop { try await b.reconnected(1) } else { try? await b.reply("Okay."); try await b.renew(.renewal) }
    await b.pass(8000)
    #expect(b.posts <= (what == "words only" ? 1 : 0),"\(b.posts) presses")
    if what == "words only" && how == .renewal { #expect(b.posts == 1,"the words held the send") }
    #expect(b.told("Say it to Sam as well"),"the words did not reach the model")
    try await b.ask(" Send it now."); try await b.look()
    #expect(try await b.first("after the words arrived","\(how.rawValue), \(what)"))
    await b.end()
}

// One press for each approved card. The same approval cannot be used twice.
@MainActor @Test(arguments:[false,true])
func oneCardOnePress(key: Bool) async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.body = "Hello"
    #expect(try await b.send(key:key))
    let used = try #require(t.line.executed.last)
    #expect(b.posts == 1)
    for _ in 0..<2 { _ = await b.bridge.run(used,ticket:t.reviewExecutor.generation,confirmed:true) }
    await b.pass(60_000)
    #expect(b.posts == 1 && b.cards == 1,"one approval pressed \(b.posts) times")
    await b.end()
}

// a. A payment or a deletion that the model declares waits for a Yes. Silence, No and a Stop do nothing.
@MainActor @Test(arguments:["payment","deletion"],["Pay $40","删除","Continue","7",""])
func aDeclaredPaymentOrDeletionWaitsForYes(effect: String,name: String) async throws {
    for answer in ["silence","no","stop","escape","spoken yes","yes"] { for key in [false,true] {
        let b = PolicyBench(), w = b.world
        try await b.start("Press it"); try await b.look()
        w.sendName = name
        try await b.send(key:key,effect:effect,details:false) {
            #expect(b.panel.cards.isEmpty,"a countdown")
            switch answer {
            case "stop": try await b.stop(.voice)
            case "escape": try await b.stop(.escape)
            case "spoken yes": try await b.t.say(" Yes."); #expect(b.app.decision.pending,"a voice answered the card")
            case "silence": break
            default: b.app.bubble.answer(answer == "yes")
            }
        }
        await b.pass(30_000)
        #expect(b.panel.cards.isEmpty && b.posts == (answer == "yes" ? 1 : 0),"\(answer), \(key ? "key" : "click"): \(b.why())")
        await b.end()
    } }
}

// b. Stop during the card of a swapped button.
@MainActor @Test(arguments:PolicyBench.Stop.allCases.filter { $0 != .sound },[false,true])
func stopHoldsWhateverTheButtonBecame(stop: PolicyBench.Stop,key: Bool) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Press 7"); try await b.look()
    w.sendName = "7"; w.body = "Hello"
    b.panel.onCard = { w.sendName = "9"; w.control = 5; w.grown = 3; w.place.window = 5; w.repainted = true }
    try await b.send(key:key) { await b.pass(4900); try await b.stop(stop) }
    await b.pass(20_000)
    #expect(b.posts == 0 && w.touched.isEmpty)
    await b.end()
}

// c. The act names a picture that Tandem has recorded, and the displays are as they were in it. Nothing else.
// What did not run comes back as skipped with a current picture, and Tandem never runs it later by itself.
@MainActor @Test(arguments:["display","layout","unknown picture"],["before the card","during the card","at the press"])
func onlyTheFrameCheckRefuses(what: String,moment: String) async throws {
    for key in [false,true] {
        if key && moment == "at the press" || what == "unknown picture" && moment == "at the press" { continue }
        let b = PolicyBench(), w = b.world
        try await b.start(); try await b.look()
        w.body = "Hello"
        let frame = b.t.line.frames
        b.record(frame)
        let change = {
            switch what {
            case "layout": w.second = DisplayGeometry(id:2,x:100,y:0,widthPt:100,heightPt:100,scale:1)
            case "display": w.screen = DisplayGeometry(id:2,x:0,y:0,widthPt:100,heightPt:100,scale:2)
            default: b.bridge.requireNewFrame()
            }
        }
        switch moment { case "before the card": change(); case "at the press": w.onMove = change; default: b.panel.onCard = change }
        let pictures = b.t.line.frames
        try await b.send(key:key,frame:frame)
        #expect(b.posts == 0,"it went to \(w.posts)")
        #expect(b.results() == ["skipped stale_context"],"\(moment), \(key ? "key" : "click"): \(b.results()) \(b.why())")
        #expect(b.t.line.frames > pictures,"no current picture")
        await b.pass(20_000); try await b.look()
        #expect(b.posts == 0 && w.touched.isEmpty && w.keys.isEmpty,"Tandem ran it later by itself")
        await b.end()
    }
}

// The displays change while a batch of three runs. The reply says what ran, what was cut and what never began.
@MainActor @Test(arguments:["after the first","inside the second"])
func aBatchCutByANewLayoutSaysWhatRan(moment: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Fill it in"); try await b.look()
    let change = { w.second = DisplayGeometry(id:2,x:100,y:0,widthPt:100,heightPt:100,scale:1) }
    if moment == "after the first" { w.onTouch = change } else { w.onText = { if w.body.count == 3 { change() } } }
    let pictures = b.t.line.frames
    try await b.act([PolicyBench.click(.other),["do":"type","text":"abcdef"],["do":"key","chord":"down"]])
    #expect(w.touched == [.other] && !w.keys.contains(125))
    if moment == "after the first" {
        #expect(w.body.isEmpty)
        #expect(b.results() == ["succeeded","skipped stale_context","skipped stale_context"],"\(b.results())")
    } else {
        #expect(w.body == "abc")
        #expect(b.results().count == 3 && b.results()[0] == "succeeded" && b.results()[1].hasPrefix("failed") && b.results()[2].hasPrefix("skipped"),"\(b.results())")
        #expect(b.told("3 of 6"),"the reply does not say how much was typed: \(b.why())")
    }
    #expect(b.t.line.frames > pictures,"no current picture")
    let body = w.body
    await b.pass(20_000); try await b.look()
    #expect(w.touched == [.other] && w.body == body && !w.keys.contains(125),"Tandem ran the rest later by itself")
    await b.end()
}

// b. The user goes to another app during the card. That is their hand on the Mac, so nothing goes.
@MainActor @Test(arguments:["Cmd+Tab","a click on another app"],[false,true])
func theUserSwitchingAppsTakesOver(how: String,key: Bool) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start(); try await b.look()
    w.body = "Hello"
    try await b.send(key:key) {
        await b.pass(2000)
        if how == "Cmd+Tab" { b.input(.keyDown,48,flags:Keys.flags(for:["cmd"])) } else { b.input(.mouseDown) }
        w.place = PolicyWorld.claude
        await b.pass(50)
        if how == "Cmd+Tab" { b.input(.keyUp,48,flags:Keys.flags(for:["cmd"])) } else { b.input(.mouseUp) }
    }
    #expect(b.cards == 1)
    await b.pass(20_000)
    #expect(b.posts == 0 && w.touched.isEmpty && w.keys.isEmpty,"it went to \(w.posts)")
    await b.end()
}

// d. A real macOS security or permission dialog, or a password field. Not even a Yes presses it.
@MainActor @Test(arguments:[false,true],["external","payment","none"])
func aSecurityDialogStaysWithTheUser(key: Bool,effect: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Press it"); try await b.look()
    w.protected = true
    try await b.send(key:key,effect:effect,details:false) { b.app.bubble.answer(true); b.app.bubble.reviewShortcut?() }
    await b.pass(20_000)
    #expect(b.posts == 0 && b.cards == 0)
    await b.end()
}

// e. A frame that is too old, a malformed call and a point outside the picture.
@MainActor @Test func whatCannotRunDoesNotRun() async throws {
    let b = PolicyBench(), w = b.world
    try await b.start(); try await b.look()
    b.record(b.t.line.frames)
    let old = b.t.line.frames
    for _ in 0..<2 { try await b.look() }
    b.bridge.requireNewFrame()
    try await b.act([PolicyBench.click(.other)],frame:old)
    try await b.act([["do":"click","x":400,"y":400]]); try await b.look()
    try await b.act([["do":"fly"]]); try await b.look()
    #expect(w.touched.isEmpty && b.posts == 0 && b.cards == 0)
    #expect(try await b.step("control","the next good call",[PolicyBench.click(.other)]) { w.touched == [.other] })
    await b.end()
}
