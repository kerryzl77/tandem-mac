#if DEBUG
import AppKit
import ClockSupport
import Testing
@testable import TandemInput
@testable import TandemCore
@testable import TandemLive
@testable import TandemSession
@testable import TandemApp

// Owner decision, December 31: a send the model proposes in a running session shows its card for five
// seconds and goes. Only the user's Stop or takeover prevents it. Nothing optional can: not the Tab key,
// a covered panel, the focus in Tandem's field, a slow Mac, a sound or a resting hand on the mouse.
// Real: controller, card, clock logic, loop, brain, review, ledger, bridge, executor.
// Faked: the transcript, the model's calls, the receiving app and macOS. No window is shown, no key is taken.
@MainActor private final class Desk {
    let w = Withdrawal(), app: Controller, tap = UserInputTap()
    var t: Talk { w.t }
    var posts: Int { w.box.posts.count }
    var cards: Int { t.log.rows.filter { $0["type"] as? String == "review_shown" && $0["timed"] as? Bool == true }.count }
    var pressedAt: ContinuousClock.Instant?, fieldHadKeys: Bool?      // When the send reached the receiver.
    var approved: (() -> Void)?             // Once, after the card and before the press.
    var pressing: (() -> Void)?, after: (() -> Void)?     // Once, when the press goes down, and when it is over but the act is not.
    var elsewhere = ""                      // Letters that landed in another app.
    private var calls = 0, time = 5.0

    init() {
        _ = NSApplication.shared
        app = Controller(clock:w.t.clock)
        app.renderOffscreen = true
        // The real panel, which is covered in a test. Another app owns Tab.
        app.offscreenCountdown = app.bubble
        app.shortcut.claimTab = { _,_ in false }
        tap.executor = w.t.reviewExecutor
        app.attach(w.t.loop,executor:w.t.reviewExecutor,voice:true)
        let shown = w.t.loop.onAnswer
        w.t.loop.onAnswer = { [unowned self] in w.t.answers.append($0); shown?($0) }
    }
    func start(_ request: String = "Send Robin: Hello") async throws {
        try await w.start(source:"unused",request:request)
        t.loop.onReady?()
        t.brain.onAct = t.loop.onAct
        t.decide = t.loop.reviewHandler(bridge:w.bridge,denyRisky:false) { [unowned self] in await app.confirm($0) }
        let run = t.dispatch
        // As in Loop.attempt: the hooks before a batch and the session's own check after it.
        t.dispatch = { [unowned self] act,approved in
            try? t.loop.beforeAct?(act)
            if approved, let hook = self.approved { self.approved = nil; hook() }
            let result = await run!(act,approved)
            if approved, let hook = self.after { self.after = nil; hook() }
            try? t.loop.checkInput()
            return result
        }
    }
    func end() async { app.detach(); await t.finish() }
    func settle() async { for _ in 0..<60 { await Task.yield() } }
    func pass(_ ms: Int) async { for _ in 0..<(ms/50) { t.clock.advance(.milliseconds(50)); await settle() } }
    func silence() async { for _ in 0..<400 where app.decision.pending { await pass(50) } }
    func input(_ kind: ObservedInput.Kind,key: UInt16? = nil,flags: UInt64 = 0,at p: CGPoint = CGPoint(x:5,y:5)) {
        time += 1
        var e = ObservedInput(kind:kind,keyCode:key,time:time,x:key == nil ? p.x : nil,y:key == nil ? p.y : nil)
        e.flags = flags
        _ = tap.route(e,filter:false)
    }
    var field: NSTextField { app.bubble.views[1].subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable }! }
    // The field's editor, while the keyboard belongs to Tandem's field.
    var editor: NSTextView? { app.bubble.editing ? field.currentEditor() as? NSTextView : nil }
    // As on the Mac: the tap sees each key first, then the window with the keyboard gets the letter.
    func write(_ text: String) async {
        for c in text {
            input(.keyDown,key:c == " " ? 49 : 0)
            if let editor { editor.insertText(String(c),replacementRange:NSRange(location:NSNotFound,length:0)) } else { elsewhere.append(c) }
            input(.keyUp,key:c == " " ? 49 : 0)
            await settle()
        }
    }
    func pressReturn() async {
        input(.keyDown,key:36)
        if editor != nil { _ = field.sendAction(field.action,to:field.target) } else { elsewhere += "\n" }
        await settle()
        input(.keyUp,key:36)
        await settle()
    }
    func button(_ title: String) -> (NSButton,CGPoint) {
        let root = app.bubble.views[1], b = root.subviews.compactMap { $0 as? NSButton }.first { $0.title == title }!
        let point = root.window!.convertPoint(toScreen:root.convert(CGPoint(x:b.frame.midX,y:b.frame.midY),to:nil))
        return (b,Displays.toAppKit(point))     // The flip is its own inverse.
    }
    // A note the user pinned, and the middle of a view as the input tap reports it.
    func pin() {
        #expect(app.bubble.scratchpad(.add(id:"n",text:"The line for Robin",anchor:.automatic))?.count == 1)
        notes.forEach { $0.window?.orderFrontRegardless() }     // Marks it as open. No window is shown in a test.
    }
    var notes: [NSView] { Array(app.bubble.views.dropFirst(2)) }
    func point(of view: NSView) -> CGPoint {
        Displays.toAppKit(view.window!.convertPoint(toScreen:view.convert(CGPoint(x:view.bounds.midX,y:view.bounds.midY),to:nil)))
    }
    func escape() async {
        time += 1; _ = tap.route(.init(kind:.keyDown,keyCode:53,time:time),filter:true)
        await settle()
        time += 1; _ = tap.route(.init(kind:.keyUp,keyCode:53,time:time),filter:true)
    }
    func sound() async throws {
        t.line.emit(["type":"input_audio_buffer.speech_started","event_id":UUID().uuidString])
        try await t.drain()
    }
    // The model's own stop, in a new response while the card is open.
    func modelStop() async throws {
        calls += 1
        t.delegate("halt\(calls)"); t.created("halt\(calls)")
        t.line.emit(["type":"response.output_item.done","response_id":"halt\(calls)",
                     "item":["type":"function_call","name":"stop","call_id":"stop\(calls)","arguments":"{}"]])
        try await t.drain()
    }
    // One proposal. True if a card opened, and `during` runs on the open card.
    @discardableResult func send(_ how: String = "click",effect: String = "external",during: (() async throws -> Void)? = nil) async throws -> Bool {
        calls += 1
        let frame = "f_\(t.line.frames)", call = "card\(calls)", before = cards
        w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:w.screen))
        let command: Object = how == "click" ? ["do":"click","x":60,"y":30] : ["do":"key","chord":how]
        var packet: Object = ["frame_id":frame,"commands":[command],"effect":effect]
        if effect == "external" {
            packet["send"] = ["kind":"message","authority":"ordinary","recipient":w.box.to,"body":w.box.body] as Object
        }
        let note: () -> Void = { [unowned self] in pressedAt = t.clock.now; fieldHadKeys = app.bubble.editing; if let hook = pressing { pressing = nil; hook() } }
        w.box.onDown = note; w.box.onCommand = note
        let json = String(decoding:try JSONSerialization.data(withJSONObject:packet),as:UTF8.self)
        var done = false
        let job = Task { @MainActor in defer { done = true }; try? await t.plain(call,arguments:json) }
        for _ in 0..<6000 where !done && !app.decision.pending { await Task.yield() }
        let opened = app.decision.pending
        if opened { await settle(); if let during { try await during() } else { await silence() } }
        for _ in 0..<60_000 where !done { await Task.yield() }
        job.cancel()
        return opened && (effect != "external" || cards == before + 1)
    }
    func reply(_ text: String = "Okay.") async throws {
        for _ in 0..<2 {
            calls += 1
            let before = t.answers.count
            t.created("say\(calls)")
            t.line.emit(["type":"response.output_text.done","response_id":"say\(calls)","text":text])
            t.line.emit(["type":"response.completed","response":["id":"say\(calls)"]])
            try await t.drain()
            if t.answers.count > before { return }
        }
    }
    func ask(_ words: String) async throws {
        calls += 1
        try await t.say(words); t.delegate("ask\(calls)"); try await t.look("ask\(calls)")
    }
    // Everything the model has received so far.
    var told: String { t.lines.flatMap(\.sent).map { String(describing:$0) }.joined(separator:"\n") }
    var why: String {
        t.log.rows.filter { ["review_choice","review_validated","timer_refused","pause"].contains($0["type"] as? String ?? "") }
            .suffix(6).map { row in row.map { "\($0)=\($1)" }.sorted().joined(separator:",") }.joined(separator:" ; ")
    }
}

private let presses = ["click","cmd+return"]

// Another app owns Tab and other windows cover the card. The send still goes, five seconds after the card.
@MainActor @Test(arguments:presses) func aCardNeedsNeitherTabNorAnUncoveredPanel(how: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let shown = t.clock.now
    let opened = try await d.send(how) {
        #expect(!d.app.shortcut.tabActive)
        await d.pass(4950)
        #expect(d.app.decision.pending && d.posts == 0)
        await d.pass(50)
    }
    #expect(opened,"\(d.why)")
    #expect(d.posts == 1 && d.pressedAt == shown + .seconds(5),"\(d.why)")
    // One press for one card.
    await d.pass(6000)
    #expect(d.posts == 1)
    await d.end()
}

// The focus is in Tandem's own field, empty or with unfinished words. The card runs, the words stay, and
// the keys go to the receiving app before the press.
@MainActor @Test(arguments:["","Did the last"],presses) func focusInTandemsFieldNeverHoldsASend(draft: String,how: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    d.app.bubble.show(focus:true)
    d.app.bubble.restoreDraft(draft)
    #expect(d.app.bubble.editing)
    let opened = try await d.send(how) {
        d.app.bubble.show(focus:true)
        await d.silence()
    }
    #expect(opened,"\(d.why)")
    #expect(d.posts == 1 && d.fieldHadKeys == false && !t.loop.paused && d.app.bubble.draft == draft,"\(d.why)")
    await d.end()
}

// Control. Someone typing in Tandem's field right now has taken over.
@MainActor @Test func typingInTandemsFieldIsATakeover() async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    try await d.reply("Ready.")
    d.app.bubble.show(focus:true)
    d.app.bubble.restoreDraft("Wai")
    d.input(.keyDown,key:0)
    #expect(!t.loop.paused)
    t.loop.onAct?()
    #expect(t.loop.paused && d.app.bubble.draft == "Wai" && d.app.bubble.editing)
    await d.pass(6000)
    #expect(t.loop.paused && d.posts == 0)
    await d.end()
}

// A request typed into the panel, then a keyboard send for it.
@MainActor @Test(arguments:presses) func aTypedRequestThenAKeyboardSendGoes(how: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start("Open the thread")
    try await d.reply("It is open.")
    d.app.bubble.show(focus:true)
    d.input(.keyDown,key:36)
    d.app.bubble.enter("Send Robin: Hello")
    try await t.drain()
    try await t.look("typed")
    #expect(try await d.send(how),"\(d.why)")
    #expect(d.posts == 1 && d.fieldHadKeys == false,"\(d.why)")
    await d.end()
}

// One deadline: five seconds after the card opened. A slow or sleeping Mac neither moves it nor loses the send.
@MainActor @Test(arguments:["late","stalled","last second","past the end","asleep"],presses)
func aLateTickNeverLosesTheSend(how: String,press: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let shown = t.clock.now
    let (from,jump): (Int,Duration) = ["late":(2000,.milliseconds(1500)),"stalled":(2000,.seconds(3)),"last second":(4500,.milliseconds(500)),
                                       "past the end":(2000,.seconds(7)),"asleep":(2000,.seconds(3600))][how]!
    let opened = try await d.send(press) {
        await d.pass(from)
        #expect(d.app.decision.pending && d.posts == 0)
        t.clock.advance(jump)
        await d.settle()
        #expect(d.app.decision.pending == (how == "late"))
        await d.silence()
    }
    #expect(opened,"\(d.why)")
    let end = max(.seconds(5),.milliseconds(from) + jump)
    #expect(d.posts == 1 && d.pressedAt == shown + end,"\(d.why)")
    await d.pass(6000)
    #expect(d.posts == 1)
    await d.end()
}

// A stop given while the Mac stalls, and handled before the tick that ends the card, wins.
@MainActor @Test(arguments:["button","escape","model"],[Duration.seconds(3),.seconds(3600)])
func aStopDuringAStallWins(stop: String,jump: Duration) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let opened = try await d.send {
        await d.pass(2000)
        t.clock.advance(jump)
        // Nothing has run since the jump, so the tick is still waiting for its turn.
        switch stop {
        case "button": d.app.stop(control:.menu)
        case "escape": d.input(.keyDown,key:53)
        default: t.brain.onModelStop?()
        }
        await d.settle()
        #expect(!d.app.decision.pending)
    }
    #expect(opened,"\(d.why)")
    #expect(d.posts == 0 && d.app.busy,"\(d.why)")
    await d.pass(6000)
    #expect(d.posts == 0)
    await d.end()
}

// A sound without words holds nothing: not this card, not the press after it and not the next card.
@MainActor @Test(arguments:["at once","last moment","before the press"],presses) func aSoundNeverHoldsASend(when: String,how: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let shown = t.clock.now
    if when == "before the press" {
        d.approved = { t.line.emit(["type":"input_audio_buffer.speech_started","event_id":"late"]) }
    }
    let opened = try await d.send(how) {
        if when == "last moment" { await d.pass(4950) }
        if when != "before the press" { try await d.sound() }
        #expect(d.app.decision.pending)
        await d.silence()
    }
    #expect(opened,"\(d.why)")
    #expect(d.posts == 1 && d.pressedAt == shown + .seconds(5),"\(d.why)")
    try await t.look("after"); try await d.reply("Sent.")
    try await d.ask("Now send Robin the second note")
    d.w.box.body = "Second"
    #expect(try await d.send(how) && d.posts == 2,"\(d.why)")
    await d.end()
}

// Speech, a sound or words, ends no card. The model hears the words and decides. Its stop ends the card at once.
// The cost, for the owner: a "stop" whose words, or whose answer from the model, come after the fifth second
// comes too late. The message has gone, and the model learns that it has.
@MainActor @Test(arguments:["words only","model stops at 2 s","model stops at 4.9 s","model stops too late"],presses)
func onlyTheModelsStopEndsACardAfterSpeech(when: String,how: String) async throws {
    let d = Desk(), t = d.t, stopped = when.hasSuffix(" s")
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let shown = t.clock.now
    let opened = try await d.send(how) {
        await d.pass(when.contains("4.9") ? 4800 : 1900)
        try await d.sound()
        try await t.say("Stop.")
        await d.pass(100)
        #expect(d.app.decision.pending && d.posts == 0)
        if stopped { try await d.modelStop(); #expect(!d.app.decision.pending) }
        await d.silence()
    }
    #expect(opened,"\(d.why)")
    if when == "model stops too late" { try await d.modelStop() }
    #expect(d.posts == (stopped ? 0 : 1) && d.app.busy,"\(d.why)")
    if stopped { #expect(d.why.contains("source=model"),"\(d.why)") } else { #expect(d.pressedAt == shown + .seconds(5)) }
    #expect(d.told.contains("Stop."))
    await d.pass(6000)
    #expect(d.posts == (stopped ? 0 : 1))
    await d.end()
}

// On a payment card a spoken Yes is no Yes, and the card stays readable while the model speaks.
@MainActor @Test(arguments:["payment","deletion"]) func speechNeverAnswersAPaymentCard(effect: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let opened = try await d.send(effect:effect) {
        t.loop.onSpeech?(); t.loop.onSpeechStandby?(); t.loop.onVoiceReply?("One moment."); t.loop.onAnswer?("One moment.")
        try await t.say("Yes.")
        #expect(d.app.decision.pending && d.posts == 0)
        d.app.bubble.choose(true)
    }
    #expect(opened && d.posts == 1,"\(d.why)")
    await d.end()
}

// 26 ms after the card ended the mouse moved, and the approved press was cut off.
// That was the hand of a user who had only waited. Moving the pointer alone stops no send, and letting go of a key
// that was down on the card stops none either. A click or a key press does.
@MainActor @Test(arguments:[ObservedInput.Kind.mouseMove,.keyUp,.flagsChanged,.keyDown,.mouseDown],presses)
func aRestingHandAfterTheCardIsNoTakeover(kind: ObservedInput.Kind,how: String) async throws {
    let d = Desk(), t = d.t, takeover = [.keyDown,.mouseDown].contains(kind)
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    d.approved = { t.clock.advance(.milliseconds(26)); d.input(kind,key:[.keyDown,.keyUp].contains(kind) ? 0 : nil) }
    #expect(try await d.send(how) { d.input(.mouseMove); await d.silence() },"\(d.why)")
    #expect(d.posts == (takeover ? 0 : 1) && t.loop.paused == takeover,"\(d.why)")
    if !takeover {
        // The press is over. Moving the mouse during other work takes over again.
        d.app.update(.action,nil)
        #expect(!d.app.handle(.init(kind:.mouseMove,time:90)))
    }
    await d.end()
}

// After the timer, Tab or a typed Yes a click, a scroll or a key is a takeover, before, during and after the press.
// Moving the pointer is one only after the press. The hand that clicked Yes may go on moving then too.
@MainActor @Test(arguments:["timer","tab","click","typed yes"],[ObservedInput.Kind.mouseMove,.mouseDown,.scroll,.keyDown])
func inputDuringAnApprovedAct(approval: String,kind: ObservedInput.Kind) async throws {
    for moment in ["before","press","rest"] {
        let d = Desk(), t = d.t, harmless = kind == .mouseMove && (approval == "click" || moment != "rest")
        defer { t.loop.stop(); d.app.detach() }
        try await d.start()
        var moved = false
        let act = { moved = true; d.input(kind,key:kind == .keyDown ? 0 : nil) }
        switch moment { case "before": d.approved = act; case "press": d.pressing = act; default: d.after = act }
        let opened = try await d.send(effect:["click","typed yes"].contains(approval) ? "payment" : "external") {
            await d.pass(1000)
            switch approval {
            case "tab": d.app.bubble.reviewShortcut?()
            case "click": d.app.bubble.choose(true)
            case "typed yes": d.app.bubble.enter("yes")
            default: await d.silence()
            }
        }
        #expect(opened && moved,"\(moment) \(d.why)")
        #expect(t.loop.paused == !harmless,"\(moment) \(d.why)")
        #expect(d.posts == (moment == "before" && !harmless ? 0 : 1),"\(moment) \(d.why)")
        await d.end()
    }
}

// A key that was down when the card ended comes up during the press. A modifier that goes down is a takeover.
@MainActor @Test(arguments:["tab","shift","one of two","shift down"]) func lettingGoOfAKeyIsNoTakeover(key: String) async throws {
    let d = Desk(), t = d.t, shift = Keys.flags(for:["shift"]), both = Keys.flags(for:["shift","option"])
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    d.approved = {
        switch key {
        case "tab": d.input(.keyUp,key:48)
        case "shift": d.input(.flagsChanged,key:56)
        case "one of two": d.input(.flagsChanged,key:58,flags:shift)
        default: d.input(.flagsChanged,key:56,flags:shift)
        }
    }
    let opened = try await d.send {
        switch key {
        case "tab": d.input(.keyDown,key:48); d.app.bubble.reviewShortcut?()
        case "shift": d.input(.flagsChanged,key:56,flags:shift)
        case "one of two": d.input(.flagsChanged,key:58,flags:both)
        default: break
        }
        await d.silence()
    }
    #expect(opened && t.loop.paused == (key == "shift down") && d.posts == (key == "shift down" ? 0 : 1),"\(d.why)")
    await d.end()
}

// While the card is open the hand has to reach Stop, No and Yes, so movement cancels nothing.
// A click, a scroll, a drag or a key outside Tandem does.
@MainActor @Test(arguments:[ObservedInput.Kind.mouseMove,.mouseDown,.mouseDrag,.scroll,.keyDown],["external","payment"])
func inputOutsideAnOpenCard(kind: ObservedInput.Kind,effect: String) async throws {
    let d = Desk(), t = d.t, moves = kind == .mouseMove
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let opened = try await d.send(effect:effect) {
        await d.pass(1000)
        for _ in 0..<(moves ? 20 : 1) { d.input(kind,key:kind == .keyDown ? 0 : nil); try? t.loop.checkInput() }
        #expect(d.app.decision.pending == moves && t.loop.paused == !moves)
        if effect == "payment", moves { d.app.bubble.choose(true) } else { await d.silence() }
    }
    #expect(opened && d.posts == (moves ? 1 : 0),"\(d.why)")
    await d.end()
}

// One press of the shortcut can arrive twice, by two routes. A Stop after another control's Stop is a second one.
@MainActor @Test(arguments:[("button","chord",true),("button","shortcut",true),("button","panel",true),("menu","chord",true),
                            ("menu","shortcut",true),("chord","chord",true),("shortcut","shortcut",true),("panel","panel",true),
                            ("chord","shortcut",false),("chord","panel",false),("shortcut","panel",false)])
func aStopRightAfterAStoppedCard(first: String,second: String,ends: Bool) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    func press(_ control: String) {
        switch control {
        case "button": d.app.bubble.cancel("Stopped")
        case "menu": d.app.stop(control:.menu)
        case "chord": d.input(.keyDown,key:Keys.codes["."],flags:Keys.flags(for:["cmd","shift"]))
        case "shortcut": d.app.shortcut.stop()
        default: d.app.bubble.cancel(PanelKeys.periodStop)
        }
    }
    let opened = try await d.send {
        await d.pass(1000)
        press(first)
        #expect(!d.app.decision.pending && d.app.busy)
        await d.pass(100)
        press(second)
        #expect(d.app.busy == !ends)
    }
    #expect(opened && d.posts == 0,"\(d.why)")
    await d.end()
}

// The user corrects Tandem in its own field while a send counts down. The first letter ends the attempt. No letter
// is lost, Return sends the words once, and the model may propose again.
@MainActor @Test(arguments:["letters","command v","menu paste","composed"],[1000,4900])
func typingACorrectionEndsTheCountdown(how: String,at: Int) async throws {
    let d = Desk(), t = d.t, words = "Make it Rae", none = NSRange(location:NSNotFound,length:0)
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let opened = try await d.send {
        d.app.bubble.show(focus:true)
        await d.pass(at)
        // The focus, a modifier alone and the voice shortcut change nothing.
        d.input(.flagsChanged,key:56,flags:Keys.flags(for:["shift"])); d.input(.flagsChanged,key:56)
        d.input(.keyDown,key:49,flags:Keys.flags(for:["control"])); d.input(.keyUp,key:49)
        #expect(d.app.decision.pending && d.app.bubble.editing)
        switch how {
        case "letters": await d.write("M")
        case "command v":
            d.input(.keyDown,key:9,flags:Keys.flags(for:["cmd"]))
            #expect(!d.app.decision.pending)
            d.editor?.insertText("M",replacementRange:none)
        case "menu paste": d.editor?.insertText("M",replacementRange:none)
        default:
            d.input(.keyDown,key:0)
            d.editor?.setMarkedText("m",selectedRange:NSRange(location:1,length:0),replacementRange:none)
            await d.pass(200)
            #expect(d.editor?.hasMarkedText() == true)
            d.editor?.insertText("M",replacementRange:none)
            d.input(.keyUp,key:0)
        }
        await d.settle()
        #expect(!d.app.decision.pending && t.loop.paused && d.app.bubble.draft == "M" && d.app.bubble.editing)
        await d.write("ake it")
        await d.pass(3000)      // A pause to think.
        await d.write(" Rae")
    }
    #expect(opened && d.posts == 0 && d.elsewhere.isEmpty && d.app.bubble.draft == words,"\(d.why)")
    await d.pressReturn()
    try await t.drain()
    #expect(d.app.bubble.draft.isEmpty && !t.loop.paused && d.app.busy)
    #expect(t.loop.requests.filter { $0.contains(words) }.count == 1 && d.told.contains(words))
    await d.pass(6000)
    #expect(d.posts == 0)
    try await t.look("corrected")
    #expect(try await d.send() && d.posts == 1,"\(d.why)")
    await d.end()
}

// The field has the focus and nothing is typed: Tab still sends now, Escape and Stop still end the card.
@MainActor @Test(arguments:["tab","escape","stop"]) func theCardsKeysWorkFromTandemsField(key: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let opened = try await d.send {
        d.app.bubble.show(focus:true)
        await d.pass(1000)
        switch key {
        case "tab": d.input(.keyDown,key:48); #expect(d.app.decision.pending); d.app.bubble.reviewShortcut?(); d.input(.keyUp,key:48)
        case "escape": await d.escape()
        default: d.app.stop(control:.menu)
        }
        #expect(!d.app.decision.pending)
    }
    #expect(opened && d.posts == (key == "tab" ? 1 : 0) && !t.loop.paused && d.app.busy,"\(d.why)")
    await d.end()
}

// "yes", letter by letter, on a payment card. Typing it closes nothing.
@MainActor @Test(arguments:["payment","deletion"]) func aYesTypedLetterByLetterApproves(effect: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let opened = try await d.send(effect:effect) {
        d.app.bubble.show(focus:true)
        await d.write("yes")
        #expect(d.app.decision.pending && d.posts == 0 && d.app.bubble.draft == "yes")
        await d.pressReturn()
    }
    #expect(opened && d.posts == 1 && d.elsewhere.isEmpty && !t.loop.paused && d.app.bubble.draft.isEmpty,"\(d.why)")
    await d.end()
}

// A Yes/No card ends in the middle of a sentence. Every letter stays in Tandem's field, behind an earlier draft.
@MainActor @Test(arguments:["expires","model"],["","Wait with this."]) func wordsTypedAcrossTheEndOfACard(end: String,earlier: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    d.app.bubble.restoreDraft(earlier)
    let opened = try await d.send(effect:"payment") {
        d.app.bubble.show(focus:true)
        #expect(d.app.bubble.draft.isEmpty)
        await d.pass(14_900)
        await d.write("no")     // The start of a sentence, and also a whole answer.
        #expect(d.app.decision.pending)
        if end == "model" { try await d.modelStop() } else { await d.pass(150) }
        #expect(!d.app.decision.pending)
        await d.write("t to Robin")
    }
    #expect(opened && d.posts == 0 && d.elsewhere.isEmpty && d.app.bubble.editing,"\(d.why)")
    #expect(d.app.bubble.draft == (earlier.isEmpty ? "" : earlier + " ") + "not to Robin")
    await d.end()
}

// The mouse goes down before the card ends and comes up after it. Stop stops at the press. The release does nothing.
@MainActor @Test(arguments:["stop","close","card","yes"],[true,false]) func aPressHeldAcrossTheEndOfACard(control: String,late: Bool) async throws {
    let d = Desk(), t = d.t, yes = control == "yes", end = yes ? 15_000 : 5000
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    d.app.bubble.show()
    if ["stop","close"].contains(control) {
        let (b,_) = d.button(control == "stop" ? "Stop" : "×")
        let mask = NSEvent.EventTypeMask(rawValue:UInt64(b.sendAction(on:.leftMouseDown)))
        #expect(mask.contains(.leftMouseDown) && !mask.contains(.leftMouseUp))
    }
    // performClick would run a nested event loop, which ends an async test process.
    func click(_ title: String) { let b = d.button(title).0; _ = b.sendAction(b.action,to:b.target) }
    var point = CGPoint(x:100,y:70)
    // Pressed on the card's own panel, and still down when the send goes.
    if control == "card", late { d.approved = { d.input(.mouseDrag,at:point); d.input(.mouseUp,at:point) } }
    let opened = try await d.send(effect:yes ? "payment" : "external") {
        if yes { point = d.button("Yes").1 } else if control != "card" { point = d.button(control == "stop" ? "Stop" : "×").1 }
        await d.pass(late ? end - 100 : 1000)
        d.input(.mouseDown,at:point)
        #expect(d.app.bubble.controlInput(.init(kind:.mouseDown,time:1,x:point.x,y:point.y)) && d.app.decision.pending)
        switch control {
        case "stop","close": click(control == "stop" ? "Stop" : "×"); #expect(!d.app.decision.pending)
        case "yes": await d.pass(300); d.input(.mouseUp,at:point); click("Yes"); d.app.bubble.answer(true)
        default: if !late { d.app.bubble.answer(false) }
        }
        await d.pass(300)
        if !yes, !(control == "card" && late) { d.input(.mouseUp,at:point) }
        try? t.loop.checkInput()
    }
    // A Yes released after the card ran out approves nothing.
    let goes = control == "card" ? late : yes ? !late : false
    #expect(opened && d.posts == (goes ? 1 : 0),"\(d.why)")
    #expect(!t.loop.paused && d.app.busy == (control != "close"),"\(d.why)")
    await d.pass(6000)
    #expect(d.posts == (goes ? 1 : 0))
    await d.end()
}

// The mouse goes down on one card and comes up on the next. The press belongs to the first card, so nothing
// happens to the second. A normal click there approves once.
@MainActor @Test(arguments:["yes, expires","yes, model","no","stop"],["payment","deletion"])
func aPressBelongsToTheCardItBeganOn(press: String,effect: String) async throws {
    let d = Desk(), t = d.t, title = press == "no" ? "No" : press == "stop" ? "Stop" : "Yes", yes = title == "Yes"
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    d.app.bubble.show()
    func act(_ title: String) { let b = d.button(title).0; _ = b.sendAction(b.action,to:b.target) }
    func hold(_ title: String,_ down: Bool) {
        d.input(down ? .mouseDown : .mouseUp,at:d.button(title).1)
        (d.button(title).0 as? ActionButton)?.held(down)
    }
    let first = try await d.send(effect:effect) {
        await d.pass(14_900)
        hold(title,true)
        if !yes { act(title) }      // These act when the mouse goes down.
        else if press == "yes, model" { try await d.modelStop() } else { await d.pass(200) }
        #expect(!d.app.decision.pending)
    }
    #expect(first && d.posts == 0 && d.app.busy && !t.loop.paused,"\(d.why)")
    try await t.look("next")
    let second = try await d.send(effect:effect) {
        await d.pass(1000)
        if yes { act("Yes") }       // AppKit sends the action when the mouse comes up.
        hold(title,false)
        await d.pass(500)
        #expect(d.app.decision.pending && d.posts == 0 && !t.loop.paused)
        hold("Yes",true); act("Yes"); hold("Yes",false)
        #expect(!d.app.decision.pending)
        act("Yes")
    }
    #expect(second && d.posts == 1 && d.app.busy && !t.loop.paused,"\(d.why)")
    await d.pass(16_000)
    #expect(d.posts == 1)
    await d.end()
}

// A watch waits for someone who is typing or has unfinished words. An empty field holds nothing back.
@MainActor @Test(arguments:["empty","draft","typing"]) func onlyTypingHoldsAWatchBack(field: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start("Watch for a PDF")
    _ = try await t.create("Watch for a PDF")
    try await t.tasks(["op":"wait","id":"t1","condition":"PDF ready"])
    try await d.reply("Watching")
    d.app.bubble.show(focus:true)
    t.clock.advance(.seconds(30))
    if field == "draft" { d.app.bubble.restoreDraft("Also look") }
    if field == "typing" { d.input(.keyDown,key:0) }
    #expect(d.app.bubble.editing)
    await t.loop.pump(changed:true,now:t.clock.now)
    #expect(t.brain.hostTurn == (field == "empty"))
    await d.end()
}

// Taking over an open card cancels that attempt. When the hands are still the model looks again by itself.
@MainActor @Test(arguments:[ObservedInput.Kind.keyDown,.mouseDown],["external","payment"])
func aTakeoverOnTheCardReturnsControl(kind: ObservedInput.Kind,effect: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let opened = try await d.send(effect:effect) {
        await d.pass(1000)
        d.input(kind,key:kind == .keyDown ? 0 : nil)
        try? t.loop.checkInput()
        #expect(t.loop.paused && !d.app.decision.pending)
        if kind == .keyDown { d.input(.keyUp,key:0) } else { d.input(.mouseUp) }
    }
    #expect(opened,"\(d.why)")
    #expect(d.posts == 0)
    await d.pass(3000)
    #expect(!t.loop.paused && d.app.busy)
    try await t.look("resumed")
    #expect(try await d.send() && d.posts == 1,"\(d.why)")
    await d.end()
}

// SPEC 2.1: a deliberate click outside the card during the countdown cancels the send. A pinned note is outside the card,
// also its own close button, which still closes it. The next send gets a full card of its own.
@MainActor @Test(arguments:["on the note","on its close button","moves the note"],[1000,4900])
func aClickOnAPinnedNoteCancelsTheSend(what: String,at ms: Int) async throws {
    let d = Desk(), t = d.t, draft = d.w.box.body
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    d.pin()
    let closes = what == "on its close button"
    let opened = try await d.send {
        await d.pass(ms)
        let note = try #require(d.notes.first), button = try #require(note.subviews.compactMap { $0 as? NSButton }.first)
        let point = closes ? d.point(of:button) : d.point(of:note)
        d.input(.mouseDown,at:point)
        if what == "moves the note" { for n in 1...5 { d.input(.mouseDrag,at:CGPoint(x:point.x - Double(n),y:point.y)) } }
        try? t.loop.checkInput()
        #expect(!d.app.decision.pending && t.loop.paused && d.app.busy,"\(d.why)")
        d.input(.mouseUp,at:point)
        if closes { _ = button.sendAction(button.action,to:button.target) }
    }
    #expect(opened && d.posts == 0 && d.w.box.body == draft && d.notes.count == (closes ? 0 : 1),"\(d.why)")
    // The model looks again by itself once the hands are still. Its new send counts from five.
    await d.pass(3000)
    #expect(!t.loop.paused && d.app.busy && d.posts == 0)
    try await t.look("resumed")
    let shown = t.clock.now
    #expect(try await d.send() && d.posts == 1 && d.cards == 2 && d.pressedAt == shown + .seconds(5),"\(d.why)")
    await d.end()
}

// What else the hand does near a note or on Tandem's own card stops no send. A Yes or No card waits for its answer.
@MainActor @Test(arguments:["moves over the note","reads the note","lets go on the note","the card","the gray box","its text field","the ball","Tab","payment","deletion"])
func otherInputNearANoteStopsNoSend(what: String) async throws {
    let d = Desk(), t = d.t, asks = ["payment","deletion"].contains(what)
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    d.app.bubble.show()
    d.pin()
    let shown = t.clock.now
    let opened = try await d.send(effect:asks ? what : "external") {
        await d.pass(1000)
        let note = d.point(of:try #require(d.notes.first)), card = CGPoint(x:100,y:70)
        @MainActor func click(_ p: CGPoint) { d.input(.mouseDown,at:p); d.input(.mouseUp,at:p) }
        switch what {
        case "moves over the note": for n in 0..<20 { d.input(.mouseMove,at:CGPoint(x:note.x + Double(n),y:note.y)) }
        case "reads the note": for _ in 0..<5 { d.input(.scroll,at:note) }
        case "lets go on the note": d.input(.mouseDown,at:card); d.input(.mouseDrag,at:note); d.input(.mouseUp,at:note)
        case "the card": click(card)
        case "the gray box": click(d.point(of:d.app.bubble.views[1]))
        case "its text field": click(d.point(of:d.field))
        case "the ball":
            let ball = d.app.bubble.views[0]
            ball.window?.orderFrontRegardless()
            click(d.point(of:ball))
        case "Tab": d.input(.keyDown,key:48); d.app.bubble.reviewShortcut?(); d.input(.keyUp,key:48)
        default: click(note)
        }
        try? t.loop.checkInput()
        #expect(!t.loop.paused && d.app.decision.pending == (what != "Tab"),"\(d.why)")
        if asks { d.app.bubble.answer(true) } else { await d.silence() }      // choose(true) would run a nested event loop here.
    }
    #expect(opened && d.posts == 1 && !t.loop.paused && d.notes.count == 1,"\(d.why)")
    if !asks, what != "Tab" { #expect(d.pressedAt == shown + .seconds(5)) }
    await d.end()
}

// Without a card a note can be clicked, moved and closed at any time. That stops nothing.
@MainActor @Test(arguments:["listening","thinking","acting"]) func aNoteStaysFreeWithoutACard(state: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    d.pin()
    d.app.update(state == "listening" ? .ready : state == "thinking" ? .request : .action,nil)
    let point = d.point(of:try #require(d.notes.first))
    for kind in [ObservedInput.Kind.mouseDown,.mouseUp] { #expect(d.app.handle(.init(kind:kind,time:90,x:point.x,y:point.y))) }
    try? t.loop.checkInput()
    #expect(!t.loop.paused && d.app.busy)
    await d.end()
}

// The user types in their own app while Tandem has nothing to do, or while a request has no words yet. The
// pause ends by itself when the hands are still. It never needs speech or a click.
@MainActor @Test(arguments:["idle","no words","while typing","stopped"]) func aPauseEndsByItself(state: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    try await d.reply("Done.")
    if state == "no words" { d.app.update(.request,nil) }
    d.input(.keyDown,key:0)
    try? t.loop.checkInput()
    #expect(t.loop.paused)
    if state == "while typing" { for _ in 0..<5 { await d.pass(1500); d.input(.keyUp,key:0); d.input(.keyDown,key:0) }; #expect(t.loop.paused) }
    d.input(.keyUp,key:0)
    if state == "stopped" { d.app.stop(); await d.pass(6000); #expect(!d.app.busy && d.posts == 0); return }
    await d.pass(3000)
    #expect(!t.loop.paused && d.app.busy && d.posts == 0)
    try await d.ask("Send it to Robin now")
    let opened = try await d.send()
    #expect(opened && d.posts == 1,"\(d.why)")
    await d.end()
}

// A typed answer. Yes sends now. Anything else cancels.
@MainActor @Test(arguments:["yes","no","Change the time first"]) func aTypedAnswerOnTheCard(words: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let opened = try await d.send { await d.pass(1000); d.app.bubble.enter(words); await d.settle(); #expect(!d.app.decision.pending) }
    #expect(opened,"\(d.why)")
    #expect(d.posts == (words == "yes" ? 1 : 0),"\(d.why)")
    await d.pass(6000)
    #expect(d.posts == (words == "yes" ? 1 : 0))
    await d.end()
}

// Every way to stop works on both kinds of card, with Tab gone and the panel covered.
@MainActor @Test(arguments:["no","card button","stop button","escape","model","typed","chord","shortcut","menu"],["external","payment","deletion"])
func everyStopWorksOnEveryCard(stop: String,effect: String) async throws {
    let d = Desk(), t = d.t
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let opened = try await d.send(effect:effect) {
        #expect(t.loop.timedReview == (effect == "external"))
        await d.pass(4950)
        switch stop {
        case "no": d.app.bubble.choose(false)
        case "card button": d.app.bubble.answer(false)
        case "stop button": d.app.bubble.cancel("Stopped")
        case "escape": await d.escape()
        case "model": t.brain.onModelStop?()
        case "typed": d.app.bubble.enter("Stop")
        case "chord": d.input(.keyDown,key:Keys.codes["."],flags:Keys.flags(for:["cmd","shift"]))
        case "shortcut": d.app.shortcut.stop()
        default: d.app.stop(control:.menu)
        }
        await d.settle()
        #expect(!d.app.decision.pending)
    }
    #expect(opened,"\(d.why)")
    #expect(d.app.busy && !t.loop.paused && d.posts == 0,"\(d.why)")
    // The same press can arrive by a second route. It is not a second Stop.
    if ["chord","shortcut"].contains(stop) { d.app.stop(control:.panelShortcut); #expect(d.app.busy) }
    await d.pass(20_000)
    #expect(d.posts == 0)
    // Only that attempt is over. The model proposes again, without a new request, and a fresh card opens.
    if !["model","typed"].contains(stop) {
        try await t.look("next")
        let again = try await d.send()
        #expect(again && d.posts == 1,"\(d.why)")
    }
    // With no card open Stop ends the session.
    d.app.stop(control:.menu)
    #expect(!d.app.busy)
    await d.end()
}

// Payment and deletion wait for Yes. Silence is No, and so is Tab.
@MainActor @Test(arguments:["payment","deletion"],["yes","typed yes","silence","tab"]) func aDeclaredPaymentWaitsForYes(effect: String,answer: String) async throws {
    let d = Desk(), t = d.t, yes = answer.hasSuffix("yes")
    defer { t.loop.stop(); d.app.detach() }
    try await d.start()
    let opened = try await d.send(effect:effect) {
        await d.pass(6000)
        #expect(d.app.decision.pending && d.posts == 0 && d.cards == 0)
        switch answer {
        case "yes": d.app.bubble.choose(true)
        case "typed yes": d.app.bubble.enter("yes")
        case "tab": d.app.bubble.reviewShortcut?(); #expect(d.app.decision.pending); await d.pass(10_000)
        default: await d.pass(10_000)
        }
    }
    #expect(opened,"\(d.why)")
    #expect(d.posts == (yes ? 1 : 0) && d.app.busy,"\(d.why)")
    await d.end()
}
#endif
