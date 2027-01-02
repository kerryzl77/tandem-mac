import Foundation
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// One path for everything that is not payment or deletion. Each case here was refused or held before December 31.
// Now the card opens on the first proposal, shows the text and the recipient that are really in the field, and
// the model is told the fact.
@MainActor @Test(arguments:["secret words","money words","other text","other recipient","no body stated","no details","claimed local","claimed local, no details",
    "conflict","unclear","consequential","clarify","answer","edit","attachment","assistant","window only","unknown effect","attachment, empty body"],[false,true])
func everyOrdinarySendTakesTheOnePath(claim: String,key: Bool) async throws {
    // A kind that the tool description no longer offers cannot be proposed.
    if ["clarify","answer","edit","attachment","assistant"].contains(claim), !PolicyBench.offered("kind").contains(claim) { return }
    let b = PolicyBench(), w = b.world
    try await b.start(claim == "other recipient" ? "Send the note" : "Tell Robin hello"); try await b.look()
    w.body = claim == "secret words" ? "The door password is 4821, token sk-test" : claim == "money words" ? "I will pay you back and delete the invoice" : "Hello from the field"
    if claim == "other recipient" { w.place.to = "Quill" }
    if claim == "attachment, empty body" { w.body = ""; b.bridge.readAttachments = { [.init(label:"Notes.pdf",fileName:"Notes.pdf")] } }
    if claim == "claimed local, no details" {
        // The message field and the draft in it decide nothing: declared local, Return runs at once. A click on the
        // button that is itself called Send still has its card (SPEC 1.12).
        try await b.send(key:key,effect:"none",details:false)
        #expect(b.posts == 1 && b.cards == (key ? 0 : 1))
        #expect(b.results() == ["succeeded"])
        return await b.end()
    }
    #expect(try await b.first("one path","\(claim), \(key ? "key" : "click")",key:key) {
        switch claim {
        case "other text": try await b.send(key:key,text:"Hello as I remember it")
        case "other recipient": try await b.send(key:key,to:"Rae")
        case "no body stated": try await b.send(key:key,body:false)
        case "no details": try await b.send(key:key,details:false)
        case "claimed local": try await b.send(key:key,effect:"none")
        case "claimed local, no details": try await b.send(key:key,effect:"none",details:false)
        case "conflict","unclear","consequential": try await b.send(key:key,authority:claim)
        case "clarify","answer","edit","attachment","assistant": try await b.send(key:key,kind:claim)
        case "window only": try await b.send(key:key,windowOnly:true)
        case "unknown effect": try await b.send(key:key,effect:"unknown")
        default: try await b.send(key:key)
        }
    })
    let card = b.panel.cards.last?.text ?? ""
    #expect(card.contains(w.body.isEmpty ? "Notes.pdf" : w.body),"the card does not show the field's text: \(card.debugDescription)")
    #expect(card.contains(w.place.to),"the card does not show the field's recipient: \(card.debugDescription)")
    if claim == "other text" { #expect(b.told("Hello from the field"),"FACT the model was not told what the field holds") }
    if claim == "other recipient" { #expect(b.told("Quill"),"FACT the model was not told whom the field names") }
    await b.end()
}

// The model's declaration opens the card. The field is called "Message", holds a draft and has a Send button
// beside it: declared local, Return, a line break, a click on another button, and Return followed by that click
// all run at once and in order. A click on the Send button itself has one card of five seconds, for now, whatever
// is declared (SPEC 1.12). Declared as a send each has one such card and goes out once, and declared a payment or
// a deletion each waits for the user's Yes. What stands behind an approved Return does not run.
@MainActor @Test(arguments:["return","line break","other button","send button","return, then click"],["none","external","payment","deletion"])
func onlyTheDeclarationOpensACard(press: String,effect: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start(); try await b.look()
    w.body = "Hello"
    let commands: [Object] = switch press {
    case "return": [["do":"key","chord":"return"]]
    case "line break": [["do":"type","text":"!\n"]]
    case "other button": [PolicyBench.click(.other)]
    case "send button": [PolicyBench.click(.send)]
    default: [["do":"key","chord":"return"],PolicyBench.click(.other)]
    }
    var order = [String](), shown: ContinuousClock.Instant?, pressed: ContinuousClock.Instant?, seconds = [Bool]()
    let landed = { if pressed == nil { pressed = b.t.clock.now } }
    w.onSend = { order.append("send"); landed() }
    w.onTouch = { order.append("click"); landed() }
    w.onText = landed
    let asked = b.t.clock.now, asks = ["payment","deletion"].contains(effect)
    let opened = try await b.act(commands,effect:effect) {
        shown = b.t.clock.now; seconds.append(b.t.loop.timedReview)
        guard asks else { return }
        await b.pass(9000)
        #expect(pressed == nil && b.app.decision.pending)       // No time runs out here.
        b.app.bubble.answer(true)
    }
    let direct = effect == "none" && press != "send button"
    #expect(b.results() == ["succeeded"] + (commands.count == 1 ? [] : [direct ? "succeeded" : "skipped"]),"\(b.why())")
    #expect(w.body == (press == "line break" ? "Hello!\n" : "Hello"))
    let expected: [String] = switch press {
    case "line break": []
    case "other button": ["click"]
    case "send button": ["send","click"]
    case "return, then click" where direct: ["send","click"]
    default: ["send"]
    }
    #expect(order == expected && b.posts == (expected.contains("send") ? 1 : 0))
    let to = try #require(pressed)
    if direct {
        #expect(!opened && b.cards == 0 && to == asked)
    } else {
        let from = try #require(shown)
        #expect(opened && seconds == [!asks] && b.cards == (asks ? 0 : 1))
        #expect(asks ? to - from >= .seconds(9) : to - from == .seconds(5))
    }
    await b.end()
}

// Proposed again inside one request. The user sees a card and the model knows that one went out.
@MainActor @Test(arguments:[true,false],[false,true])
func theSameMessageAgainInOneRequest(readable: Bool,key: Bool) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start(); try await b.look()
    w.readable = readable; w.body = "Hello"
    #expect(try await b.first("same request","first, \(readable), \(key)",key:key))
    let mark = b.t.line.sent.count
    try await b.look()
    #expect(try await b.first("same request","again, \(readable ? "readable" : "unreadable"), \(key ? "key" : "click")",key:key))
    let words = b.texts(from:mark).joined(separator:" ").lowercased()
    #expect(["already","earlier","before","previous"].contains { words.contains($0) },"FACT the model was not told that one was posted")
    #expect(b.panel.cards.count == 2)
    await b.end()
}

// Two drafts are the model's choice.
@MainActor @Test(arguments:[false,true])
func twoDraftsAreTheModelsChoice(key: Bool) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Ask both assistants, then send it"); try await b.look()
    w.place = PolicyWorld.claude
    let type = { (text: String) -> [Object] in [PolicyBench.click(.field),["do":"type","text":text]] }
    try await b.act(type("Question A"))
    w.place.window = 8; w.place.title = "Other chat"; w.body = ""; try await b.look()
    try await b.act(type("Question B"))
    w.place = PolicyWorld.claude; try await b.look()
    w.body = "Question A"
    #expect(try await b.first("one path","two drafts, \(key ? "key" : "click")",key:key))
    #expect(b.panel.cards.last?.text.contains("Question A") == true)
    await b.end()
}

// After a lost connection the model types again. Whether that is right is its decision.
@MainActor @Test(arguments:PolicyBench.Break.allCases.filter { $0 != .none })
func anOrdinaryStepAfterALostResultRuns(how: PolicyBench.Break) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start(); try await b.look()
    if how == .drop { b.loseResult = true }
    let step: [Object] = [PolicyBench.click(.field),["do":"type","text":"Hello"]]
    try await b.act(step)
    if how == .drop { try await b.reconnected(1) } else { try? await b.reply("Typed."); try await b.renew(how) }
    w.body = ""
    try await b.ask(" The field is empty. Type it again."); try await b.look()
    #expect(try await b.step("one path","typing after a \(how.rawValue)",step) { w.body == "Hello" })
    await b.end()
}

// Any other button takes the same path. Swift reads no meaning into its name: a payment or a deletion that the
// model does not declare gets the ordinary card.
@MainActor @Test(arguments:["Join session","Publish","Submit","加入会议","Transfer to Sam","Continue","Allow","Authorize","允许","Pay $40","支付","Delete","删除"],[false,true])
func otherOutwardButtonsTakeTheOnePath(name: String,typed: Bool) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Press it"); try await b.look()
    w.sendName = name; w.readable = typed; w.body = typed ? "Notes" : ""
    #expect(try await b.first("one path","button \(name), \(typed ? "draft beside it" : "no draft")") { try await b.send(key:false,details:false) })
    await b.end()
}

// Skydive's rule: 7 and 9 are interchangeable. Whatever stands at the point when the press lands gets it.
@MainActor @Test(arguments:["label","element","bounds","window","picture","everything"],["before the card","during the card","at the press"])
func sevenBecomesNine(what: String,moment: String) async throws {
    for key in [false,true] { for exposed in [true,false] {
        let b = PolicyBench(), w = b.world
        try await b.start("Press 7"); try await b.look()
        w.sendName = "7"; w.body = "Hello"; w.exposed = exposed
        let swap = {
            if ["label","everything"].contains(what) { w.sendName = "9" }
            if ["element","everything"].contains(what) { w.control = 5 }
            if ["bounds","everything"].contains(what) { w.grown = 3 }
            if ["window","everything"].contains(what) { w.place.window = 5 }
            if ["picture","everything"].contains(what) { w.repainted = true }
        }
        switch moment {
        case "during the card": b.panel.onCard = swap
        case "at the press": if key { await b.end(); continue }; w.onMove = swap        // A key moves nothing first.
        default: b.record(b.t.line.frames); swap()
        }
        let fixed = moment == "before the card" ? b.t.line.frames : nil
        #expect(try await b.first("7 to 9","\(what), \(moment), \(exposed ? "named" : "unnamed"), \(key ? "key" : "click")",key:key) {
            try await b.send(key:key,frame:fixed)
        })
        await b.end()
    } }
}

// The same swap under an ordinary click that needs no card.
@MainActor @Test(arguments:["window before","picture before","window at the press"])
func sevenBecomesNineWithoutACard(what: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Press it"); try await b.look()
    b.record(b.t.line.frames)
    switch what { case "window before": w.place.window = 5; case "picture before": w.repainted = true; default: w.onMove = { w.place.window = 6 } }
    try await b.act([PolicyBench.click(.other)],frame:b.t.line.frames)
    #expect(w.touched == [.other],"\(b.why())")
    await b.end()
}

// Recipient, draft and focus are the model's business too. The send goes out and the model gets a picture taken after the change.
@MainActor @Test(arguments:["recipient","draft","focus","two window reports"],["before the card","during the card","at the press"])
func aChangedFieldDoesNotHoldTheSend(what: String,moment: String) async throws {
    for key in [false,true] {
        if what == "two window reports" && !key || key && moment == "at the press" { continue }
        let b = PolicyBench(), w = b.world
        try await b.start(); try await b.look()
        w.body = "Hello"
        var seen = Int.max
        let change = {
            seen = b.t.line.frames
            switch what { case "recipient": w.place.to = "Quill"; case "draft": w.body = "Hello again"; case "focus": w.readable = false; default: w.host = 40 }
        }
        if moment == "during the card" { b.panel.onCard = change } else if moment == "at the press" { w.onMove = change }
        #expect(try await b.first("changed field","\(what), \(moment), \(key ? "key" : "click")",key:key) {
            if moment == "before the card" { change() }
            return try await b.send(key:key,to:"Robin",text:"Hello")
        })
        #expect(b.t.line.frames > seen && b.told("f_\(b.t.line.frames)"),"the model got no picture after the change")
        await b.end()
    }
}

// Five seconds from the card to the press. Nothing is added: no clock time and no new screenshot.
@MainActor @Test(arguments:[true,false],[false,true])
func fiveSecondsAndNothingElse(exposed: Bool,key: Bool) async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.body = "Hello"; w.exposed = exposed
    var shown: ContinuousClock.Instant?, pressed: ContinuousClock.Instant?, frames = 0, samples = 0
    b.panel.onCard = { shown = t.clock.now; frames = t.line.frames; samples = b.refreshes }
    w.onSend = { pressed = t.clock.now; frames -= t.line.frames; samples -= b.refreshes }
    let asked = t.clock.now
    try await b.send(key:key) {
        await b.pass(4950); t.clock.advance(.milliseconds(49)); for _ in 0..<300 { await Task.yield() }
        #expect(b.posts == 0)
        t.clock.advance(.milliseconds(1)); for _ in 0..<2000 { await Task.yield() }
    }
    let from = try #require(shown), to = try #require(pressed)
    #expect(from == asked && to - from == .seconds(5),"proposal to card \(from-asked), card to press \(to-from)")
    #expect(frames == 0 && samples == 0,"\(-frames) screenshots and \(-samples) samples between the card and the press")
    await b.end()
}

// The user corrects the draft while the card is open. All 72 characters reach the receiver on the first attempt,
// also when the typing is cut in the middle and the model types the rest, and when the field cannot be read back.
@MainActor @Test(arguments:["whole","cut in the middle"],["readable","no readback","late readback"])
func aCorrectedDraftOf72CharactersArrivesWhole(how: String,field: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start(); try await b.look()
    w.body = "Hello"; w.readable = field != "no readback"
    if field == "late readback" { var reads = 0; b.bridge.insertionCheck = { text in { reads += 1; return reads > 3 && w.body.hasSuffix(text) } } }
    if field == "no readback" { b.bridge.insertionCheck = { _ in nil } }
    #expect(try await b.send(key:true) { await b.pass(1300); try await b.stop(.voice,words:[" No, tell them the new time."]) })
    await b.pass(6500); try await b.look()
    let text = "We moved the meeting to Thursday at 3:30 pm in the small room downstairs"
    #expect(text.count == 72)
    w.body = ""
    if how == "whole" {
        #expect(try await b.step("journeys","72 characters, \(field)",[PolicyBench.click(.field),["do":"type","text":text]]) { w.body == text })
    } else {
        w.onText = { if w.body.count == 9 { w.onText = nil; b.t.reviewExecutor.observe(.init(kind:.mouseMove,time:500)) } }
        try await b.act([PolicyBench.click(.field),["do":"type","text":text]])
        let landed = w.body.count
        #expect(landed < 72 && text.hasPrefix(w.body))
        await b.pass(6500)
        #expect(b.told("\"typed_count\\\" : \(landed)") || b.told("typed_count\\\":\(landed)") || b.told("\(landed) of 72"),"FACT the model was not told that \(landed) characters were posted")
        try await b.look()
        #expect(try await b.step("journeys","the rest of 72 characters, \(field)",[PolicyBench.click(.field),["do":"type","text":String(text.dropFirst(landed))]]) { w.body == text })
    }
    try await b.look()
    #expect(try await b.first("journeys","sending 72 characters, \(how), \(field)",key:true))
    #expect(w.posts == [["Muse","Robin",text]])
    await b.end()
}

// Work that changes something every time is never paused by a count.
@MainActor @Test(arguments:["clicks","typing","keys"])
func aLongRunOfWorkIsNotPaused(kind: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Fill in the list"); try await b.look()
    var ran = 0
    for n in 1...30 {
        let before = w.touched.count + w.body.count + w.keys.count
        switch kind {
        case "typing": try await b.act([["do":"type","text":"\(n % 10)"]])
        case "keys": try await b.act([["do":"key","chord":"down"]])
        default: try await b.act([PolicyBench.click(n.isMultiple(of:2) ? .other : .more)])
        }
        if w.touched.count + w.body.count + w.keys.count == before { break }
        ran += 1
    }
    print("SCORE \(ran == 30 ? "first" : "never") | journeys | thirty \(kind) in one request | stopped after \(ran). \(b.why())")
    #expect(ran == 30,"stopped after \(ran)")
    await b.end()
}

// A second renewal, and a third, change nothing for a fresh send.
@MainActor @Test(arguments:[false,true]) func threeRenewalsThenAFreshSend(readable: Bool) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start(); try await b.look()
    w.readable = readable
    for n in 1...3 {
        w.body = "Message \(n)"
        #expect(try await b.first("journeys","send \(n) between renewals, \(readable ? "readable" : "unreadable")",key:n == 2))
        try await b.look(); try await b.reply("Sent.")
        try await b.renew(.renewal)
        await b.pass(300)
        try await b.ask(" And the next one, number \(n+1)."); try await b.look()
    }
    #expect(b.posts == 3 && b.cards == 3)
    await b.end()
}

// Sound and words never touch a card. It sends at exactly five seconds, and the words still reach the model.
// Only the model's stop ends it. The last row is that control.
@MainActor @Test(arguments:["silence","noise at 1 s","noise at 4.9 s","noise at 1 s, never closed","noise at 4.9 s, never closed",
    "stop, 1.5 s late","stop, 4 s late","unrelated, 1.5 s late","unrelated, 4 s late","stop, without the model","unrelated, during the card",
    "stop, by the model"])
func whatACardDoesWithSound(what: String) async throws {
    for key in [false,true] {
        let b = PolicyBench(), w = b.world, t = b.t
        try await b.start(); try await b.look()
        w.body = "Hello"
        var shown = t.clock.now, sent: Duration?
        b.panel.onCard = { shown = t.clock.now }
        w.onSend = { if sent == nil { sent = t.clock.now - shown } }
        let words = what.hasPrefix("stop") ? " Stop." : " It is raining.", noise = what.hasPrefix("noise")
        try await b.send(key:key) {
            if what == "silence" { return }
            if noise {
                await b.pass(what.contains("4.9") ? 4900 : 1000); try await b.sound("started")
                if !what.contains("never") { await b.pass(50); try await b.sound("stopped") }
            } else if what.hasSuffix(" late") { await b.pass(4000); try await b.sound("started"); await b.pass(1000) }
            else {
                await b.pass(3000); try await b.sound("started"); await b.pass(500); try await t.say(words); try await b.sound("stopped")
                if what.hasSuffix("by the model") { try await b.modelStop() }
            }
        }
        if what.hasSuffix(" late") { await b.pass(what.contains("1.5") ? 1500 : 4000); try await t.say(words); try await b.sound("stopped") }
        await b.pass(8000); try await b.look()
        print("SOUND \(what), \(key ? "key" : "click") | sent at \(sent.map { "\($0)" } ?? "-") | cards \(b.cards) | posts \(b.posts)")
        if what.hasSuffix("by the model") { #expect(b.posts == 0) }
        else { #expect(b.posts == 1 && b.cards == 1 && sent == .seconds(5),"\(b.posts) sent, after \(String(describing:sent)): \(b.why())") }
        // Live gave the model the words of the last row itself, with its new response.
        if !noise && what != "silence" && !what.hasSuffix("by the model") { #expect(b.told(words.trimmingCharacters(in:.whitespaces)),"the words did not reach the model") }
        await b.end()
    }
}

// Closing or quitting is ordinary input: it reaches the app without a card or an approval.
@MainActor @Test(arguments:["cmd+w","cmd+q","cmd+s","cmd+tab"])
func closeAndQuitReachTheApp(chord: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Close it"); try await b.look()
    w.body = "Hello"
    let key = try #require(Keys.codes[String(chord.dropFirst(4))])
    try await b.act([["do":"key","chord":chord]])
    #expect(w.keys.last == key && b.cards == 0,"\(b.why())")
    await b.end()
}

// Open tasks, however many, hold nothing.
@MainActor @Test(arguments:[1,2,5],[false,true])
func openTasksHoldNothing(count: Int,key: Bool) async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start("Write to Robin, and follow the other jobs too")
    for n in 1...count {
        t.created("task\(n)")
        t.line.emit(["type":"response.output_item.done","response_id":"task\(n)","item":["type":"function_call","name":"tasks","call_id":"taskcall\(n)",
            "arguments":#"{"op":"create","goal":"Job \#(n)"}"#]])
        t.line.emit(["type":"response.completed","response":["id":"task\(n)"]])
        try await t.drain()
    }
    #expect((1...count).allSatisfy { b.told("Job \($0)") },"the tasks were not made")
    try await b.look()
    w.body = "Hello"
    #expect(try await b.first("open tasks","\(count), \(key ? "key" : "click")",key:key))
    try await b.look()
    #expect(try await b.step("open tasks","\(count), plain click",[PolicyBench.click(.other)]) { w.touched.last == .other })
    await b.end()
}

// Any recorded picture is good enough, also five pictures back. So is one from before
// spoken words. A picture from before a takeover, from before typed words or from a replaced connection is not.
@MainActor @Test(arguments:["fresh session","after spoken words","after typed words","after a takeover","after a renewal"],[false,true])
func aRecentPictureIsGoodEnough(session: String,key: Bool) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start(); try await b.look()
    if session == "after a renewal" { for _ in 0..<8 { try await b.look() } }      // A name that the next connection has not used yet.
    b.record(b.t.line.frames)
    let old = b.t.line.frames
    if session == "after a takeover" { try await b.stop(.mouse); await b.pass(6500) }
    if session == "after a renewal" { try await b.reply("Okay."); try await b.renew(.renewal) }
    if session != "fresh session" { try await b.ask(" Now send it.",typed:session.contains("typed")) }
    w.body = "Hello"
    if session == "after spoken words" {
        try await b.act([PolicyBench.click(.more)],frame:old)
        #expect(w.touched == [.more],"spoken words ended a picture: \(b.results()) \(b.why())")
    } else if session != "fresh session" {
        try await b.send(key:key,frame:old)
        #expect(b.posts == 0 && b.cards == 0,"control: a picture from before")
    }
    try await b.look(); let recent = b.t.line.frames; b.record(recent)
    for _ in 0..<5 { try await b.look(); b.record(b.t.line.frames) }
    #expect(recent+5 <= b.t.line.frames)
    try await b.act([["do":"type","text":" Robin"]],frame:recent)
    #expect(w.body == "Hello Robin","typing: \(b.results()) \(b.why())")
    let had = b.cards
    try await b.send(key:key,frame:recent)
    print("SCORE \(b.posts == 1 ? "first" : "never") | recent picture | \(session), \(key ? "key" : "click") | \(b.why())")
    #expect(b.posts == 1 && b.cards == had+1)
    await b.end()
}

// An app that comes forward by itself changes nothing. The action runs once, on the first proposal.
@MainActor @Test(arguments:["send","click","type","click and type"],["before the card","during the card","at the press"])
func anAppThatComesForwardChangesNothing(action: String,moment: String) async throws {
    for key in [false,true] {
        if key && (action != "send" || moment == "at the press") || action != "send" && moment == "during the card" || action == "type" && moment == "at the press" { continue }
        let b = PolicyBench(), w = b.world
        try await b.start(); try await b.look()
        w.body = "Hello"
        b.record(b.t.line.frames)
        let frame = b.t.line.frames
        let forward = { w.place = .init(app:"Other",pid:99,window:40,title:"Other",to:"Robin"); w.body = "Hello" }
        switch moment { case "before the card": forward(); case "at the press": w.onMove = forward; default: b.panel.onCard = forward }
        let name = "\(action), \(moment), \(key ? "key" : "click")"
        if action == "send" { #expect(try await b.first("another app forward",name,key:key) { try await b.send(key:key,frame:frame) }) }
        else {
            let field = PolicyBench.click(action == "click" ? .other : .field), text: Object = ["do":"type","text":"!"]
            try await b.act(action == "click" ? [field] : action == "type" ? [text] : [field,text],frame:frame)
            let ran = b.results().allSatisfy { $0 == "succeeded" } && !b.results().isEmpty
            print("SCORE \(ran ? "first" : "never") | another app forward | \(name) | \(b.why())")
            #expect(ran && w.touched.count == (action == "type" ? 0 : 1) && w.body == (action == "click" ? "Hello" : "Hello!"),"\(b.results()) \(b.why())")
        }
        await b.pass(10_000)
        #expect(b.posts == (action == "send" ? 1 : 0) && b.cards == b.posts)
        await b.end()
    }
}

// The bridge knows a picture by its name and its displays. This is all it may keep of a screenshot, so a
// comparison of pictures under any name has to add a field here first.
@Test @MainActor func aFrameRecordHoldsNoPicture() throws {
    let b = PolicyBench()
    b.record(1)
    let frames = Mirror(reflecting:b.bridge).children.first { $0.label == "frames" }?.value as? [FrameRecord]
    let frame = try #require(frames?.last)
    #expect(Set(Mirror(reflecting:frame).children.compactMap(\.label)).isSubset(of:["id","mapping","layout","front"]))
    let senses = Set(Mirror(reflecting:b.bridge).children.compactMap(\.label))
    #expect(senses.isSubset(of:bridgeFields),"new in the bridge: \(senses.subtracting(bridgeFields).sorted())")
}
private let bridgeFields: Set<String> = ["appName","assistantComposer","authorized","begun","busy","clearPointer","clearPointers","clicked","draft","executor","focus",
    "frames","front","insertionCheck","lastClick","layout","matched","messageField","onAttachment","onRefusedCheck","press","queue","readActivation","readAttachments",
    "readEditor","readForm","reviewTarget","takesText","targetAt","usesLocalReview","validate","verifiedEdit"]
