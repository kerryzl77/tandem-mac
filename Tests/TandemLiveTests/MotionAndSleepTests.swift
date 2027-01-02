#if DEBUG
import AppKit
import ClockSupport
import Testing
@testable import TandemApp
@testable import TandemCapture
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// Spec 2.1 and 2.3. The controller, card, countdown, loop, brain and executor are the product's. The clock, the
// system's notices of sleep and the receiving app are not.

// Moving the pointer alone stops no send and moves no deadline, from the open card through the press. A click outside
// the card stops it at each of these moments. After either, the draft is there and the next instruction works.
@MainActor @Test(arguments:["second one","second four","as the timer ends","26 ms after approval","at the press"],[false,true])
func movingThePointerStopsNoSend(moment: String,key: Bool) async throws {
    for click in [false,true] {
        let b = PolicyBench(), w = b.world, t = b.t
        try await b.start(); try await b.look()
        w.body = "Hello"
        func hand() {
            if click { b.input(.mouseDown); b.input(.mouseUp) } else { for _ in 0..<5 { b.input(.mouseMove) } }
        }
        var touched = false, pressed: ContinuousClock.Instant?, ready = t.clock.now
        w.onSend = { pressed = t.clock.now }
        if moment == "at the press" {
            let touch = { touched = true; if click { b.clickElsewhere() } else { b.t.reviewExecutor.observe(.init(kind:.mouseMove,time:500,x:5,y:5)) } }
            if key { w.onReturn = touch } else { w.onMove = touch }
        }
        if moment.hasPrefix("26") {
            let run = try #require(t.dispatch)
            t.dispatch = { act,approved in
                if approved, !touched { touched = true; t.clock.advance(.milliseconds(26)); hand() }
                return await run(act,approved)
            }
        }
        let opened = try await b.send(key:key) {
            ready = t.clock.now
            switch moment {
            case "second one": await b.pass(1000); touched = true; hand()
            case "second four": await b.pass(4000); touched = true; hand()
            case "as the timer ends":
                await b.pass(4950)
                let choices = t.log.count("review_choice")
                t.clock.advance(.milliseconds(50))
                for _ in 0..<2000 where b.app.decision.pending { await Task.yield() }
                // The timer has answered and the session has not heard it yet.
                #expect(!b.app.decision.pending && t.log.count("review_choice") == choices)
                touched = true; hand()
            default: break
            }
        }
        // Return is already down when the click comes, so that send has left.
        let left = !click || (moment == "at the press" && key)
        #expect(opened && touched && b.cards == 1)
        #expect(b.posts == (left ? 1 : 0) && t.loop.paused == click,"click \(click), \(b.why())")
        if !click { #expect(pressed == ready + .milliseconds(moment.hasPrefix("26") ? 5026 : 5000)) }
        #expect(w.body == "Hello" && b.app.busy)
        if click { await b.pass(6500) }
        #expect(!t.loop.paused)
        try? await b.reply("Okay.")
        try await b.ask(" Send it once more."); try await b.look()
        #expect(try await b.first("motion","after \(click ? "a click" : "movement") at \(moment)",key:key))
        await b.end()
    }
}

extension PolicyBench {
    func willSleep() { power.post(name:NSWorkspace.willSleepNotification,object:nil) }
    func didWake() { power.post(name:NSWorkspace.didWakeNotification,object:nil) }
    var interrupted: Int { texts().filter { $0.contains("The countdown was unavailable or interrupted. The action didn’t run.") }.count }
}

// The Mac sleeps at second three and wakes two hours later. The old card presses nothing, whatever comes first after
// waking: the notice or the late timer. The model gets the fact and a current picture once the Mac is awake, and a new
// proposal gets five seconds of its own.
@MainActor @Test(arguments:["notice before sleep","timer, then notice","notice, then timer"],[false,true])
func sleepEndsACountdown(order: String,key: Bool) async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.body = "Hello"
    let frames = t.line.frames
    let opened = try await b.send(key:key) {
        await b.pass(3000)
        if order == "notice before sleep" { b.willSleep(); await b.pass(1000) }
        #expect(t.line.frames == frames && b.interrupted == 0)
        t.clock.suspend(.seconds(7200))
        if order != "notice, then timer" {
            await b.settle()
            #expect(b.posts == 0 && t.line.frames == frames && b.interrupted == 0,"the model is asked before the Mac is awake")
        }
        b.didWake()
        await b.settle()
        #expect(!b.app.decision.pending)
    }
    #expect(opened)
    #expect(b.posts == 0 && b.cards == 1 && b.interrupted == 1 && t.line.frames > frames,"\(b.why())")
    #expect(w.body == "Hello" && b.app.busy && !t.loop.paused)
    #expect(t.loop.conversation.lines(unsent:[],secure:false).contains { "\($0)".contains("it was interrupted. The action did not run. 0 inputs were posted.") })
    await b.pass(10_000)
    #expect(b.posts == 0 && b.cards == 1)
    // The same request goes on. Nobody has to ask again.
    var shown = t.clock.now, pressed: ContinuousClock.Instant?
    w.onSend = { pressed = t.clock.now }
    let again = try await b.send(key:key) { shown = t.clock.now }
    #expect(again)
    #expect(b.posts == 1 && b.cards == 2 && pressed == shown + .seconds(5),"\(b.why())")
    await b.end()
}

// The connection does not survive the sleep. The next one gets the fact, a picture and the request.
@MainActor @Test(arguments:["before the notice","after the notice","after the model was told"]) func sleepThatLosesTheConnection(when: String) async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.body = "Hello"
    let opened = try await b.send(key:false) {
        await b.pass(3000)
        b.willSleep()
        t.clock.suspend(.seconds(7200))
        if when != "before the notice" { b.didWake() }
        if when == "after the model was told" { await b.settle() }
        b.losing = true; t.line.close()
        await b.settle()
    }
    #expect(opened)
    b.didWake()
    try await b.reconnected(1)
    #expect(b.posts == 0 && b.cards == 1 && b.app.busy && !t.loop.paused)
    #expect(t.line.frames > 0 && t.line.creates == 1 && b.told("it was interrupted. The action did not run. 0 inputs were posted."),"\(b.why())")
    #expect(b.told("Tell Robin hello") && w.body == "Hello")
    await b.pass(10_000)
    #expect(b.posts == 0)
    #expect(try await b.send(key:false) && b.posts == 1 && b.cards == 2)
    await b.end()
}

// A busy Mac fires the timer three seconds late. It was awake, so the send goes, once.
@MainActor @Test(arguments:[false,true]) func aLateTimerStillSends(notice: Bool) async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.body = "Hello"
    let opened = try await b.send(key:false) {
        await b.pass(3000)
        t.clock.advance(.seconds(5))
        if notice { b.didWake() }           // Of an earlier sleep.
        await b.settle()
    }
    #expect(opened)
    #expect(b.posts == 1 && b.interrupted == 0,"\(b.why())")
    await b.pass(10_000)
    #expect(b.posts == 1 && b.cards == 1)
    await b.end()
}

// Sleep that begins at or after the press leaves the result as it is.
@MainActor @Test(arguments:["at the press","after the result"]) func sleepAfterThePressChangesNothing(when: String) async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.body = "Hello"
    if when == "at the press" { w.onSend = { b.willSleep() } }
    #expect(try await b.send(key:false))
    if when == "after the result" { b.willSleep() }
    #expect(b.results() == ["succeeded"])
    t.clock.suspend(.seconds(60)); await b.settle()
    b.didWake(); await b.settle()
    #expect(b.posts == 1 && b.cards == 1 && b.interrupted == 0 && b.app.busy && !t.loop.paused)
    await b.end()
}

// Between the notice and waking the card is still the user's to close. None of these sends, not even Tab.
@MainActor @Test(arguments:["Tab","Escape","Stop","click","new words"]) func aCardHeldBySleepNeverSends(control: String) async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.body = "Hello"
    let opened = try await b.send(key:false) {
        await b.pass(3000)
        b.willSleep()
        switch control {
        case "Tab": b.app.bubble.reviewShortcut?()
        case "Escape": try await b.stop(.escape)
        case "Stop": try await b.stop(.button)
        case "click": try await b.stop(.mouse)
        default: b.app.bubble.send("Make it Rae")
        }
        await b.settle()
        #expect(!b.app.decision.pending)
        t.clock.suspend(.seconds(7200)); b.didWake(); await b.settle()
    }
    #expect(opened)
    await b.pass(10_000)
    #expect(b.posts == 0 && b.cards == 1 && w.body == "Hello" && b.app.busy && !t.loop.paused,"\(b.why())")
    try? await b.reply("Okay.")
    try await b.ask(" Send it now."); try await b.look()
    #expect(try await b.first("sleep","after \(control) before the sleep"))
    await b.end()
}

// The five seconds are over, or the user said Yes, and the Mac sleeps before the press. Two hours later nothing is
// pressed. The model hears once the Mac is awake what was typed and that nothing was pressed. The next proposal gets
// its own five seconds and no word of an earlier copy. `notice`: the notice of sleep came before the sleep.
@MainActor @Test(arguments:["Return","click","typing","payment"],[true,false])
func sleepBeforeTheApprovedPressEndsIt(what: String,notice: Bool) async throws {
    let b = PolicyBench(), w = b.world, t = b.t, typing = what == "typing"
    try await b.start(); try await b.look()
    w.body = typing ? "" : "Hello"
    var slept = false, early = 0
    let frames = t.line.frames
    func sleep() {
        slept = true
        if notice { b.willSleep() }
        t.clock.suspend(.seconds(7200))
        Task { @MainActor in
            await b.settle()
            if notice, t.line.frames > frames { early += 1 }       // The Mac is not awake yet.
            b.didWake()
        }
    }
    if typing { w.onText = { if w.body.count == 5 { w.onText = nil; sleep() } } }
    else {
        let run = try #require(t.dispatch)
        t.dispatch = { act,approved in
            if approved, !slept { sleep() }
            return await run(act,approved)
        }
    }
    var opened = false
    switch what {
    case "typing":
        let send: Object = ["kind":"message","authority":"ordinary","recipient":"Robin","body":"Hello Robin"]
        opened = try await b.act([["do":"type","text":"Hello Robin"],["do":"key","chord":"return"]],effect:"external",send:send)
    case "payment":
        w.sendName = "Pay"
        opened = try await b.send(key:false,effect:"payment",details:false) { b.app.bubble.answer(true) }
        w.sendName = "Send"
    default: opened = try await b.send(key:what == "Return")
    }
    try await t.until("the result") { !b.results().isEmpty }
    try await t.drain()
    #expect(opened && slept && early == 0 && b.posts == 0 && b.cards == (what == "payment" ? 0 : 1),"\(b.why())")
    #expect(w.body == "Hello" && b.app.busy && !t.loop.paused && t.line.frames > frames)
    let first = b.results().first ?? "", rest = b.results().dropFirst()
    #expect(first.hasPrefix(typing ? "failed" : "skipped") && rest.allSatisfy { $0.hasPrefix("skipped") },"\(b.results())")
    let words = "The Mac went to sleep before the press. The press did not run"
    #expect(b.texts().contains { $0.contains(words + ".") && $0.contains("Posted 5 of 11 characters.") == typing })
    #expect(t.loop.conversation.lines(unsent:[],secure:false).contains { "\($0)".contains(words + ", \(typing ? 5 : 0) characters posted.") })
    await b.pass(10_000)
    #expect(b.posts == 0)
    var shown = t.clock.now, pressed: ContinuousClock.Instant?
    let cards = b.cards
    w.onSend = { pressed = t.clock.now }
    let again = try await b.send(key:true) { shown = t.clock.now }
    #expect(again && b.posts == 1 && b.cards == cards + 1 && pressed == shown + .seconds(5),"\(b.why())")
    #expect(b.panel.cards.last?.text.contains("already posted") == false)
    await b.end()
}

// The user answers Yes after a short sleep under the open card. That answer is newer than the sleep and counts.
@MainActor @Test func aYesAfterASleepCounts() async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.sendName = "Pay"
    let opened = try await b.send(key:false,effect:"payment",details:false) {
        await b.pass(1000)
        b.willSleep(); t.clock.suspend(.seconds(5)); b.didWake()
        await b.settle()
        b.app.bubble.answer(true)
    }
    #expect(opened && b.posts == 1,"\(b.why())")
    await b.end()
}

// The user clicks while the Mac is still on its way to sleep. The result no longer has to come with waking, and
// nothing is pressed.
@MainActor @Test func aClickEndsTheTimeUntilWaking() async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.body = "Hello"
    var slept = false
    let run = try #require(t.dispatch)
    t.dispatch = { act,approved in
        if approved, !slept { slept = true; b.willSleep(); Task { @MainActor in await b.settle(); b.clickElsewhere() } }
        return await run(act,approved)
    }
    let opened = try await b.send(key:true)
    try await t.until("the takeover") { t.loop.paused }
    #expect(opened && b.posts == 0 && w.body == "Hello")
    b.didWake()
    await b.pass(6500)
    #expect(!t.loop.paused && b.posts == 0)
    try? await b.reply("Okay.")
    try await b.ask(" Send it now."); try await b.look()
    #expect(try await b.first("sleep","after a click before waking"))
    await b.end()
}

// The connection is lost in the sleep before the press. The next one is told that nothing was pressed.
@MainActor @Test func sleepBeforeThePressThatLosesTheConnection() async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.body = "Hello"
    var slept = false
    let run = try #require(t.dispatch)
    t.dispatch = { act,approved in
        if approved, !slept {
            slept = true
            b.willSleep(); t.clock.suspend(.seconds(7200))
            Task { @MainActor in await b.settle(); b.losing = true; t.line.close() }
        }
        return await run(act,approved)
    }
    let opened = try await b.send(key:true)
    b.didWake()
    try await b.reconnected(1)
    #expect(opened && b.posts == 0 && w.body == "Hello" && b.app.busy && !t.loop.paused)
    #expect(t.line.frames > 0 && b.told("The press did not run, 0 characters posted."),"\(b.why())")
    await b.pass(10_000)
    #expect(b.posts == 0)
    let again = try await b.send(key:true)
    #expect(again && b.posts == 1 && b.cards == 2)
    await b.end()
}

// A Yes or No card has no countdown. It waits for the user's Yes and its time runs out during the sleep, as before.
@MainActor @Test func sleepLeavesAPaymentCardAsItWas() async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.sendName = "Pay"
    let opened = try await b.send(key:false,effect:"payment",details:false) {
        await b.pass(3000)
        b.willSleep(); t.clock.suspend(.seconds(7200)); b.didWake()
        await b.settle()
    }
    #expect(opened)
    #expect(b.posts == 0 && t.loop.reviewSource == "timeout")
    await b.end()
}

// One approval covers a click into the text field, the text and Return. Moving the pointer on the way to Return stops
// nothing. A click by the user does, and Return is not pressed.
@MainActor @Test(arguments:[false,true],[false,true]) func theHandBetweenTheFieldAndReturn(types: Bool,click: Bool) async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start(); try await b.look()
    w.body = types ? "" : "Hello"
    var touched = false
    let hand = {
        touched = true
        if click { b.clickElsewhere() } else { for n in 0..<3 { t.reviewExecutor.observe(.init(kind:.mouseMove,time:500 + Double(n),x:5,y:5)) } }
    }
    if types { w.onText = { if w.body == "Hello" { w.onText = nil; hand() } } }
    else { w.onTouch = { Task { @MainActor in hand() } } }      // Once the click is through.
    var commands = [PolicyBench.click(.field)]
    if types { commands.append(["do":"type","text":"Hello"]) }
    commands.append(["do":"key","chord":"return"])
    let send: Object = ["kind":"message","authority":"ordinary","recipient":"Robin","body":"Hello"]
    let opened = try await b.act(commands,effect:"external",send:send)
    #expect(opened && touched && b.cards == 1 && w.touched == [.field] && w.body == "Hello")
    #expect(b.posts == (click ? 0 : 1) && t.loop.paused == click,"\(b.why())")
    await b.end()
}

// The Mac slept before the first press. The second card is approved and the display changes before its action begins.
// Sleep is no part of what happened to the second one.
@MainActor @Test func theNextActionIsNotToldOfAnEarlierSleep() async throws {
    let b = PolicyBench(), w = b.world, t = b.t, words = "went to sleep before the press"
    try await b.start(); try await b.look()
    w.body = "Hello"
    var approvals = 0
    let run = try #require(t.dispatch)
    t.dispatch = { act,approved in
        if approved {
            approvals += 1
            if approvals == 1 { b.willSleep(); t.clock.suspend(.seconds(7200)); b.didWake() }
            else { w.second = DisplayGeometry(id:2,x:100,y:0,widthPt:100,heightPt:100,scale:1) }
        }
        return await run(act,approved)
    }
    func records() -> Int { t.loop.conversation.lines(unsent:[],secure:false).filter { "\($0)".contains(words) }.count }
    try await b.send(key:true)
    let first = records(), notes = b.texts().filter { $0.contains(words) }.count
    #expect(first > 0 && notes > 0 && b.posts == 0)
    try await b.look()
    try await b.send(key:true)
    #expect(approvals == 2 && b.posts == 0 && b.results() == ["skipped stale_context"],"\(b.results())")
    #expect(records() == first && b.texts().filter { $0.contains(words) }.count == notes,"\(records())")
    await b.end()
}

// The screen shows nothing new after the Mac wakes, so the capture stream sends nothing. The next picture the model
// gets is still not from before the sleep: with the result of the card or of the prevented press, and with no card
// open for each way a picture is taken. If none can be had, the old one goes out with its note and the session stays.
@MainActor @Test(arguments:["card","prevented press","look","watching look","act","new connection"],[true,false])
func aPictureAfterWakingIsNotFromBeforeTheSleep(what: String,still: Bool) async throws {
    let desk = PictureDesk(), panel = PolicyPanel(), power = NotificationCenter()
    try await desk.start()
    let t = desk.t!, app = Controller(clock:t.clock,workspace:power)
    app.renderOffscreen = true
    app.offscreenCountdown = panel
    app.attach(t.loop,executor:t.reviewExecutor,voice:true)
    defer { app.detach() }
    t.loop.onReady?()
    t.loop.settings.observeChange = true
    t.loop.enableObservation(t.brain)
    let wire = t.wired
    t.wired = { wire?($0); $0.initialFrameReady = true }        // As the session wires each connection.
    t.decide = t.loop.reviewHandler(bridge:desk.bridge,denyRisky:false) { await app.confirm($0) }
    var shots = [UInt32]()
    let shoot = t.shoot!
    t.shoot = { shots.append(try desk.capture.fingerprint().first ?? 0); return try shoot() }
    _ = try await desk.look()
    let before = try #require(shots.last), count = shots.count
    func willSleep() { power.post(name:NSWorkspace.willSleepNotification,object:nil); t.clock.suspend(.seconds(7200)) }
    func didWake() { desk.capture.noStill = !still; power.post(name:NSWorkspace.didWakeNotification,object:nil) }
    var seen: Object?
    switch what {
    case "card", "prevented press":
        if what == "prevented press" {
            let run = t.dispatch!
            t.dispatch = { act,approved in
                if approved { willSleep(); Task { @MainActor in try? await Task.sleep(for:.milliseconds(20)); didWake() } }
                return await run(act,approved)
            }
        }
        var done = false
        Task { @MainActor in defer { done = true }; seen = try? await desk.click(approved:true) }
        try await desk.until("the card") { app.decision.pending }
        if what == "card" { t.clock.advance(.seconds(3)); willSleep(); didWake() }
        else { for _ in 0..<200 where app.decision.pending { t.clock.advance(.milliseconds(50)); for _ in 0..<30 { await Task.yield() } } }
        try await desk.until("the result") { done }
        #expect(desk.presses == 0 && panel.cards.count == 1)
    default:
        willSleep(); didWake()
        switch what {
        case "look": seen = try await desk.look()
        case "watching look": seen = try await desk.call("look",["change_ms":300])
        case "act": seen = try await desk.click()
        default: try await t.drop()
        }
    }
    let note = "No change of the screen has arrived since the last input finished."
    try #require(shots.count == count + 1,"\(shots.count)")
    #expect((shots.last != before) == still,"an old picture went out")
    if what == "new connection" {
        #expect(t.line.sent.contains { "\($0)".contains(note) } == !still)
    } else {
        #expect(seen?["images"] as? Int == 1 && seen?["picture_note"] as? String == (still ? nil : note),"\(seen?["picture_note"] ?? "")")
    }
    #expect(t.failure == nil && app.busy && !t.loop.paused)
    await desk.finish()
}

@MainActor @Test func theSystemClockSeesNoSleepWhileAwake() async throws {
    let clock = SystemSessionClock(), before = clock.slept
    try await clock.sleep(until:clock.now + .milliseconds(20))
    #expect(clock.slept - before < .seconds(1) && clock.slept - before > .seconds(-1))
}
#endif
