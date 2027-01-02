import TandemCore
import TandemInput
import AppKit
import ClockSupport
import Testing
@testable import TandemApp

@Test @MainActor func compactPanelReservesTheDesktop() throws {
    let b = Bubble()
    let v = b.views[1]
    b.render(.acting,"Opening Codex",active:true,microphoneMuted:false,title:"Find the recipe")
    #expect(v.bounds.width <= 268 && v.bounds.height <= 76)
    #expect(v.subviews.compactMap { $0 as? NSTextField }.contains { !$0.isHidden && $0.stringValue == "Opening Codex" })
    #expect(v.subviews.compactMap { $0 as? NSScrollView }.allSatisfy { $0.isHidden })
    try capture(v,"active")
    b.render(.listening,nil,active:true,microphoneMuted:false)
    #expect(v.bounds.height <= 44)
    try capture(v,"listening")
    b.render(.waiting,"Send to Jordan\nSee you at lunch\nEsc or No cancels",confirming:true,active:true,microphoneMuted:false)
    try capture(v,"review")
    let timer = SendCountdown()
    timer.start("Send to Robin\nThanks for the recipe")
    #expect(timer.bounds.size == CGSize(width:248,height:64))
    #expect(!timer.subviews.compactMap { $0 as? NSButton }.contains { ["Yes","No"].contains($0.title) })
    #expect(timer.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("5s") })
    timer.tick(3)
    try capture(timer,"timed")
    timer.reset()
    let buttons = v.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
    for button in buttons {
        #expect(v.bounds.contains(button.frame))
        #expect(!buttons.contains { $0 !== button && $0.frame.intersects(button.frame) })
    }
    b.render(.error,"The target moved. Check the draft.")
    try capture(v,"error")
    b.render(.idle,nil)
    try capture(v,"idle")
    func capture(_ view:NSView,_ name:String) throws {
        guard let path = ProcessInfo.processInfo.environment["TANDEM_PANEL_EVIDENCE"] else { return }
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
        view.cacheDisplay(in:view.bounds,to:rep)
        try rep.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:path).appendingPathComponent(name+".png"))
    }
}

@Test @MainActor func cancellableSendUsesOneDecision() async throws {
    let clock = ManualClock()
    let decision = Decision(clock:clock)
    // Before December 31 "hidden" (a tick that reports no visible card) and "stalled" (a tick 500 ms late) answered no.
    // Both now end like "complete": five seconds after the card opened.
    for mode in ["cancel","hidden","early","stalled","complete"] {
        var ticks = [Int]()
        let task = Task { await decision.ask(timeout:.seconds(3)) { ticks.append($0); return mode != "hidden" } }
        func ready() async throws {
            for _ in 0..<5000 {
                if !decision.pending && !ticks.isEmpty || clock.waiting(in:.seconds(1)) { return }
                await Task.yield()
            }
            throw CancellationError()
        }
        try await ready()
        switch mode {
        case "cancel": decision.resolve(false)
        case "early": decision.resolve(true,source:.tab)
        case "stalled": clock.advance(.seconds(5))
        default:
            for _ in 0..<Decision.seconds {
                clock.advance(.seconds(1))
                try await ready()
            }
        }
        let yes = await task.value
        #expect(yes == (mode != "cancel"))
        if ["hidden","stalled","complete"].contains(mode) { #expect(ticks == [4,3,2,1,0]) }
        #expect((decision.source == .countdown) == ["hidden","stalled","complete"].contains(mode))
        #expect((decision.source == .tab) == (mode == "early"))
        #expect(!decision.pending)
        clock.advance(.seconds(60))
        await Task.yield()
    }
}

@Test @MainActor func interactiveReviewKeepsSameDecisionWhenCountdownPauses() async throws {
    let clock = ManualClock()
    let decision = Decision(clock:clock)
    var ticks = 0
    let task = Task { await decision.ask { _ in ticks += 1; return true } }
    for _ in 0..<5000 where !clock.waiting(in:.seconds(1)) { await Task.yield() }
    clock.advance(.milliseconds(3900))      // Late, and before the deadline. The same card is still open.
    for _ in 0..<5000 where ticks < 3 { await Task.yield() }
    #expect(decision.pending && ticks == 3)
    decision.respond("yes")
    #expect(await task.value)
    #expect(decision.source == .typed)
    clock.advance(.seconds(90))
    #expect(!decision.pending)
}


@Test func reviewTabReleaseDoesNotInterruptTheApprovedAction() throws {
    let tab = try #require(Keys.codes["tab"])
    var keys = PanelKeys()
    let down = ObservedInput(kind:.keyDown,keyCode:tab,time:1)
    let up = ObservedInput(kind:.keyUp,keyCode:tab,time:1.1)
    let observed1 = !keys.reviewTab(down,active:false)
    #expect(observed1)
    let observed2 = !keys.reviewTab(up,active:true)
    #expect(observed2)
    let observed3 = keys.reviewTab(down,active:true)
    #expect(observed3)
    keys.endDecision()
    let observed4 = keys.reviewTab(up,active:false)
    #expect(observed4)
    let observed5 = !keys.reviewTab(up,active:false)
    #expect(observed5)
    var shifted = down
    shifted.flags = Keys.flags(for:["shift"])
    let observed6 = !keys.reviewTab(shifted,active:true)
    #expect(observed6)
}

#if DEBUG
@MainActor @Test func localDeliveryCannotLeaveTheReceiver() {
    for c: Command in [.openApp("Messages"), .key(["cmd","n"]), .key(["cmd","tab"]), .key(["cmd","shift","a"]), .key(["cmd","v"]),
                       .type("draft\n"), .click(x:1,y:1,button:.right,count:1)] {
        #expect(!AppTest.localCommand(c))
    }
    for c: Command in [.type("draft"),.type("first paragraph\nsecond paragraph"),.key(["cmd","a"]),.key(["return"]),.click(x:1,y:1,button:.left,count:1)] {
        #expect(AppTest.localCommand(c))
    }
}
#endif

@Test @MainActor func localTabDispatchesOnlyDuringTimedReview() throws {
    let bubble = Bubble()
    let panel = try #require(bubble.views[1].window as? Panel)
    var presses = 0
    func tab(_ flags: NSEvent.ModifierFlags = [], repeated: Bool = false) throws {
        let event = try #require(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,
            timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:panel.windowNumber,context:nil,characters:"\t",
            charactersIgnoringModifiers:"\t",isARepeat:repeated,keyCode:48))
        _ = panel.performKeyEquivalent(with:event)
    }
    bubble.reviewShortcut = { presses += 1 }
    try tab(.shift)
    try tab(.command)
    try tab(repeated:true)
    #expect(presses == 0)
    try tab()
    bubble.reviewShortcut = nil
    try tab()
    #expect(presses == 1)
}


// A nonactivating panel relinquishes keyboard focus before the countdown.
// AppKit can deliver Tab directly to the app without a key window.
@MainActor @Test func windowlessReviewTabGoesToTheCurrentCountdownOnly() throws {
    let app = NSApplication.shared
    let bubble = Bubble()
    var choices = 0
    let old = ProcessInfo.processInfo.systemUptime - 5
    func localTab(_ flags: NSEvent.ModifierFlags = [], time: TimeInterval? = nil) throws {
        let event = try #require(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,
            timestamp:time ?? ProcessInfo.processInfo.systemUptime,windowNumber:0,context:nil,
            characters:"\t",charactersIgnoringModifiers:"\t",isARepeat:false,keyCode:48))
        app.sendEvent(event)
    }
    bubble.reviewShortcut = { choices += 1 }
    defer { bubble.reviewShortcut = nil }
    try localTab(time:old)
    try localTab(.shift)
    #expect(choices == 0)
    try localTab()
    #expect(choices == 1)
    bubble.reviewShortcut = nil
    try localTab()
    #expect(choices == 1)
}

@Test @MainActor func parkedQuestionSurvivesAnIndependentSend() {
    let bubble = Bubble()
    bubble.restoreDraft("Did the last")
    bubble.render(.waiting,nil,confirming:false,active:true,microphoneMuted:true)
    #expect(!bubble.editing)
    bubble.render(.acting,"Sending…",active:true,microphoneMuted:true)
    #expect(bubble.draft == "Did the last")
}

// The five seconds start with the card. What macOS reports about its visibility decides nothing.
// Before December 31 "hidden" answered no and "visible" waited for the first visible frame.
@Test @MainActor func countdownWaitsForTheFirstVisibleFrameAndKeepsCancellationLive() async throws {
    for mode in ["visible","hidden","cancel"] {
        let clock = ManualClock(), decision = Decision(clock:clock)
        var ticks = [Int]()
        let task = Task { await decision.ask(countdown:{ ticks.append($0); return mode != "hidden" }) }
        for _ in 0..<5000 where !clock.waiting(in:.seconds(1)) { await Task.yield() }
        try #require(clock.waiting(in:.seconds(1)) && ticks.isEmpty)
        if mode == "cancel" { decision.resolve(false,source:.escape) }
        else {
            for _ in 0..<5 {
                for _ in 0..<5000 where !clock.waiting(in:.seconds(1)) { await Task.yield() }
                try #require(clock.waiting(in:.seconds(1)))
                clock.advance(.seconds(1))
            }
        }
        #expect(await task.value == (mode != "cancel"))
        #expect(ticks == (mode == "cancel" ? [] : [4,3,2,1,0]))
        #expect(!decision.pending)
    }
}

// Replay the review prefix of each checked lifecycle trace against the app's
// actual Decision and virtual clock. Receiver outcomes belong to the adapter.
@Test @MainActor func sendContractReviewPrefixes() async throws {
    struct Vector: Decodable {
        let policy: String
        let events: String
        let phase: String
        let allowed: Bool
    }
    let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf:root.appendingPathComponent("Tests/Fixtures/send-vectors.json"))
    let cases = try JSONDecoder().decode([Vector].self,from:data)
    var checked = 0
    for vector in cases {
        let clock = ManualClock(), decision = Decision(clock:clock)
        let timed = vector.policy == "routine"
        let review = Task {
            if timed { return await decision.ask(countdown:{ _ in true }) }
            return await decision.ask()
        }
        defer { review.cancel() }
        func settled(_ duration:Duration) async throws {
            for _ in 0..<5000 {
                if clock.waiting(in:duration) || (!decision.pending && decision.source != .interrupted) { return }
                await Task.yield()
            }
            throw CancellationError()
        }
        try await settled(timed ? .seconds(1) : .seconds(15))
        for event in vector.events.split(separator:" ").dropFirst() {
            if !decision.pending || event == "reserve" { break }
            switch event {
            case "tick":
                clock.advance(.seconds(1))
                if timed { try await settled(.seconds(1)) }
            case "typed_yes": decision.respond("yes")
            case "tab" where timed: decision.resolve(true,source:.tab)
            case "tab": break  // A manual card consumes Tab as a hint.
            case "yes": decision.resolve(true,source:.button)
            case "cancel": decision.resolve(false,source:.escape)
            case "expire":
                clock.advance(.seconds(15))
                try await settled(.seconds(1))
            default: Issue.record("Unsupported review event \(event)")
            }
        }
        #expect(decision.pending == (vector.phase == "timer"))
        if decision.pending { decision.resolve(false) }
        let allowed = await review.value
        #expect(allowed == vector.allowed, "\(vector.events)")
        checked += 1
    }
    #expect(checked == cases.count && checked >= 22)
}
