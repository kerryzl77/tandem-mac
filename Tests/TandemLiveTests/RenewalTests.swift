import ClockSupport
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
import TandemLive
@testable import TandemSession

private func act(_ commands: Command...) -> Act { Act(frameID: "f_1", commands: commands) }
private func done(_ count: Int, posted: Int? = nil) -> BatchResult {
    var result = BatchResult(Array(repeating: .ok, count: count))
    result.posted_characters = posted
    return result
}

// MARK: Effect ledger

// Nothing the ledger remembers holds an action back. The next connection is told instead.
@MainActor func runs(_ act: Act, after ledger: EffectLedger, approved: Bool = false) -> Bool {
    final class Sink: SessionLog, EventPoster {
        func write(_ direction:String, _ event:Object) {}
        func safe(_ text:String) -> String { text }
        func post(_ event:OSEvent) { Issue.record("Unexpected input") }
    }
    let sink = Sink(), loop = Loop(executor:TandemInput.Executor(testSink:sink),log:sink)
    loop.ledger = ledger
    return loop.guardEffect(act,approved:approved) == nil
}

@MainActor @Test func draftUncertaintyKeepsReplayGuardAndBlocksUnknownActivations() {
    // Whatever was lost, the note names it and the next action still runs.
    let click = Command.click(x:10,y:20,button:.left,count:1)
    for work in [act(click,.key(["cmd","a"]),.type("Thanks")), act(.type("Thanks\n")), act(.type("First\n\nSecond")), act(.key(["return"]))] {
        for approval in [false,true] {
            for completed in [false,true] {
                var ledger = EffectLedger()
                ledger.begin(callID:"edit",act:work,task:nil,needsApproval:approval)
                if completed { ledger.finish(callID:"edit",result:done(work.commands.count)) }
                ledger.connectionLost()
                #expect(ledger.entries.map(\.state) == [.uncertain] && ledger.uncertainNote() != nil)
                #expect(runs(work,after:ledger) && runs(act(.key(["cmd","s"])),after:ledger))
                #expect(runs(work,after:ledger,approved:true))
            }
        }
    }
}

@MainActor @Test func keyPressLostBeforeResultIsRefusedOnceThenAllowed() {
    // The note tells the new connection. The key itself runs at once.
    var ledger = EffectLedger()
    let save = act(.key(["cmd", "s"]))
    ledger.begin(callID: "a", act: save, task: "Save the draft")
    ledger.connectionLost()
    #expect(ledger.uncertainNote()?.contains("pressed cmd+s") == true)
    #expect(runs(save,after:ledger))
}

@MainActor @Test func differentActIsAllowedRightAway() {
    var ledger = EffectLedger()
    ledger.begin(callID: "a", act: act(.key(["cmd", "s"])), task: nil)
    ledger.connectionLost()
    #expect(runs(act(.key(["cmd", "z"])),after:ledger))
    ledger.begin(callID: "b", act: act(.type("hi"), .key(["return"])), task: nil)
    ledger.connectionLost()
    #expect(runs(act(.key(["return"]), .type("hi")),after:ledger))
}

@MainActor @Test func frameIDDoesNotMatter() {
    var ledger = EffectLedger()
    ledger.begin(callID: "a", act: Act(frameID: "f_old", commands: [.key(["return"])]), task: nil)
    ledger.connectionLost()
    #expect(ledger.uncertainNote()?.contains("pressed return") == true)
    #expect(runs(Act(frameID: "f_new", commands: [.key(["return"])]),after:ledger))
}

@MainActor @Test func approvalEffectStaysBlockedUntilNewApproval() {
    // The review asks again for a payment, so the ledger has nothing to add.
    var ledger = EffectLedger()
    let send = act(.click(x: 10, y: 20, button: .left, count: 1))
    ledger.begin(callID: "a", act: send, task: "Reply", needsApproval: true)
    ledger.connectionLost()
    #expect(ledger.uncertainNote()?.contains("Reply") == true)
    #expect(runs(send,after:ledger,approved:true))
}

@Test func deliveredBatchIsNotUncertain() {
    var ledger = EffectLedger()
    let type = act(.type("hello"))
    ledger.begin(callID: "a", act: type, task: nil)
    ledger.finish(callID: "a", result: done(1, posted: 5))
    ledger.delivered(callID: "a")
    ledger.connectionLost()
    #expect(ledger.uncertainNote() == nil)
}

@Test func finishedButUndeliveredIsUncertain() {
    var ledger = EffectLedger()
    let type = act(.type("hello"))
    ledger.begin(callID: "a", act: type, task: nil)
    ledger.finish(callID: "a", result: done(1, posted: 5))
    ledger.connectionLost()
    #expect(ledger.entries.map(\.state) == [.uncertain] && ledger.uncertainNote() != nil)
}

@Test func batchWithNoEffectIsNotUncertain() {
    var ledger = EffectLedger()
    let type = act(.type("hello"))
    ledger.begin(callID: "a", act: type, task: nil)
    ledger.finish(callID: "a", result: BatchResult([.stale]))
    ledger.begin(callID: "b", act: act(.wait(500)), task: nil)
    ledger.connectionLost()
    #expect(ledger.uncertainNote() == nil)
}

@Test func lateDeliveryFromOldConnectionIsIgnored() {
    var ledger = EffectLedger()
    let type = act(.type("hello"))
    ledger.begin(callID: "a", act: type, task: nil)
    ledger.finish(callID: "a", result: done(1))
    ledger.connectionLost()
    ledger.delivered(callID: "a")
    #expect(ledger.entries.map(\.state) == [.uncertain] && ledger.uncertainNote() != nil)
}

// The name is from the time when only the last 24 characters were kept.
@Test func uncertainNoteKeepsOnlyTheTypedTail() {
    var ledger = EffectLedger()
    let long = "START-" + String(repeating: "x", count: 40) + "-END"
    ledger.begin(callID: "a", act: act(.type(long), .click(x: 812, y: 455, button: .left, count: 2)),
                 task: "Write the note")
    var partial = BatchResult([.interrupted, .skipped])
    partial.posted_characters = 30
    ledger.finish(callID: "a", result: partial)
    ledger.begin(callID: "b", act: act(.key(["cmd", "return"])), task: nil)
    let other = "OTHER-" + String(repeating: "w", count: 3_000) + "-last"
    ledger.begin(callID: "c", act: act(.type(other)), task: nil)
    ledger.begin(callID: "d", act: act(.type("hunter2")), task: nil)
    ledger.finish(callID: "d", result: BatchResult([.failed]), hidden: true)
    ledger.connectionLost()

    let note = try! #require(ledger.uncertainNote())
    #expect(note.contains("typed 30 of \(long.count) characters: “\(long.prefix(30))”"))
    #expect(note.contains(other) && note.contains("double click") && note.contains("cmd+return"))
    #expect(note.contains("typed 7 characters into a password field") && !note.contains("hunter2"))
    #expect(!note.contains("812") && !note.contains("455") && !note.contains("call"))
}

@Test func uncertainNoteIsBounded() {
    var ledger = EffectLedger()
    for index in 0..<100 {
        ledger.begin(callID: "c\(index)", act: act(.type("text \(index)" + String(repeating: "y", count: 500))),
                     task: String(repeating: "t", count: 300))
    }
    ledger.connectionLost()
    // The ledger holds 64 entries. Every one of them is told whole.
    #expect(ledger.entries.count == EffectLedger.capacity)
    #expect(ledger.entries.first?.callID == "c36")   // The oldest make room.
    let note = try! #require(ledger.uncertainNote())
    #expect((36..<100).allSatisfy { note.contains("“text \($0)yy") } && !note.contains("more"))
}

// The same work in another shape, or different work, runs at once after a loss.
@MainActor @Test(arguments: [
    ([.type("hello")], [.type("hel"), .wait(100), .type("lo")], true),
    ([.wait(100), .type("he"), .type("llo")], [.type("hello")], true),
    ([.type("hello")], [.type("hel")], true),
    ([.type("hello")], [.type("hello"), .key(["return"])], true),
    ([.type("hello"), .key(["return"])], [.type("hello")], true),
    ([.key(["cmd", "a"]), .type("hello")], [.key(["cmd", "a"]), .type("hel")], true),
    ([.type("hello")], [.type("hello world")], true),
    ([.type("hello")], [.type("")], false),
    ([.type("hello")], [.wait(100)], false),
    ([.type("hello")], [.type("lo")], false),
    ([.type("hello")], [.type("Hello")], false),
    ([.type("hello")], [.type(" hello")], false),
    ([.type("hello")], [.type("hel"), .key(["return"]), .type("lo")], false),
    ([.type("hello"), .key(["return"])], [.type("hel"), .key(["return"])], false),
    ([.openApp("Notes"), .type("hello")], [.openApp("Mail"), .type("hello")], false),
    // A nudged click is a new action. The model decides from its fresh screenshot.
    ([.click(x: 10, y: 20, button: .left, count: 1)], [.click(x: 11, y: 20, button: .left, count: 1)], false),
] as [([Command], [Command], Bool)])
func sameWorkIsHeldInAnyShape(first: [Command], again: [Command], held: Bool) {
    var ledger = EffectLedger()
    ledger.begin(callID: "a", act: Act(frameID: "f_1", commands: first), task: nil)
    ledger.connectionLost()
    #expect(ledger.uncertainNote() != nil)
    #expect(runs(Act(frameID: "f_2", commands: again),after:ledger))
}

// Neither a part nor the whole of an approved act is held after a loss.
@MainActor @Test func onlyTheWholeApprovedActNeedsANewYes() {
    var ledger = EffectLedger()
    let send = act(.type("pay"), .key(["return"])), part = act(.type("pay"))
    ledger.begin(callID: "a", act: send, task: nil, needsApproval: true)
    ledger.connectionLost()
    #expect(ledger.uncertainNote()?.contains("pressed return") == true)
    #expect(runs(part,after:ledger) && runs(send,after:ledger,approved:true))
}

@Test func theNoteSeparatesWhatRanFromWhatIsUnknown() {
    var ledger = EffectLedger()
    ledger.begin(callID: "a", act: act(.type("hello")), task: nil)
    ledger.finish(callID: "a", result: done(1, posted: 5))
    var ran = ledger
    ran.connectionLost()
    #expect(ran.uncertainNote() == "Ran on this Mac before the connection ended; you may not have received the result: "
        + "typed 5 characters: “hello” (succeeded).")
    ledger.delivered(callID: "a")
    ledger.begin(callID: "b", act: act(.key(["return"])), task: nil)
    var unknown = ledger
    unknown.connectionLost()
    #expect(unknown.uncertainNote() == "Started before the connection ended; this Mac has no recorded outcome: pressed return.")
    ledger.finish(callID: "b", result: done(1))
    ledger.begin(callID: "c", act: act(.type("world")), task: nil, needsApproval: true)
    ledger.finish(callID: "c", result: done(1))
    ledger.begin(callID: "d", act: act(.scroll(x: 1, y: 1, dx: 0, dy: 5)), task: nil)
    ledger.connectionLost()
    #expect(ledger.uncertainNote() == """
        Ran on this Mac before the connection ended; you may not have received the result:
        pressed return (succeeded).
        typed 5 characters: “world” (succeeded). It had been approved on a card.
        Started before the connection ended; this Mac has no recorded outcome: a scroll.
        """)
}

// Settled entries make room first, so the note still names the unknown one.
@Test func aHeldActionOutlivesManySettledOnes() {
    var ledger = EffectLedger()
    ledger.begin(callID: "a", act: act(.type("hello")), task: nil)
    ledger.connectionLost()
    for index in 0..<EffectLedger.capacity {
        ledger.begin(callID: "c\(index)", act: act(.key(["down"])), task: nil)
        ledger.finish(callID: "c\(index)", result: done(1))
        ledger.delivered(callID: "c\(index)")
    }
    ledger.connectionLost()
    #expect(ledger.uncertainNote()?.contains("hello") == true)
}

// MARK: Renewal policy

@MainActor private func policy(_ clock: ManualClock, expiresIn: Duration?) -> RenewalPolicy {
    let p = RenewalPolicy(clock: clock)
    p.connected(expiresAt: expiresIn.map { clock.now + $0 })
    return p
}

@MainActor @Test func preparesAtLeadTime() {
    let clock = ManualClock()
    let p = policy(clock, expiresIn: .seconds(7_199))
    #expect(p.decide(busy: Busy()) == .none)
    clock.advance(.seconds(7_199 - 601))
    #expect(p.decide(busy: Busy()) == .none)
    clock.advance(.seconds(1))
    #expect(p.decide(busy: Busy()) == .prepare)
    #expect(p.decide(busy: Busy(responseOpen: true)) == .prepare)
    #expect(p.decide(busy: Busy(), nextReady: true) == .swap)
}

@MainActor @Test func leadTimeIsConfigurable() {
    let clock = ManualClock()
    let p = RenewalPolicy(clock: clock, settings: .init(lead: .seconds(60)))
    p.connected(expiresAt: clock.now + .seconds(120))
    #expect(p.decide(busy: Busy()) == .none)
    clock.advance(.seconds(60))
    #expect(p.decide(busy: Busy()) == .prepare)
}

@MainActor @Test func swapWaitsForEachBusyFlag() {
    let flags: [WritableKeyPath<Busy, Bool>] = [\.responseOpen, \.toolInFlight, \.approvalOpen, \.inputHeld, \.userActive]
    for flag in flags {
        let clock = ManualClock()
        let p = policy(clock, expiresIn: .seconds(300))
        var busy = Busy()
        busy[keyPath: flag] = true
        #expect(p.decide(busy: busy, nextReady: true) == .none, "\(flag)")
        busy[keyPath: flag] = false
        #expect(p.decide(busy: busy, nextReady: true) == .swap, "\(flag)")
    }
}

@MainActor @Test func forcesInsideMargin() {
    let clock = ManualClock()
    let p = policy(clock, expiresIn: .seconds(300))
    let busy = Busy(responseOpen: true, toolInFlight: true, approvalOpen: true, inputHeld: true, userActive: true)
    clock.advance(.seconds(269))
    #expect(p.decide(busy: busy, nextReady: true) == .none)
    clock.advance(.seconds(1))
    #expect(p.decide(busy: busy) == .force)
    clock.advance(.seconds(60))
    #expect(p.decide(busy: Busy()) == .force)
}

@MainActor @Test func unknownExpiryRenewsOnlyOnLoss() {
    let clock = ManualClock()
    let p = policy(clock, expiresIn: nil)
    clock.advance(.seconds(100_000))
    #expect(p.decide(busy: Busy(), nextReady: true) == .none)
    #expect(p.nextRetry == nil)
    #expect(p.lost() == .retry(at: clock.now + .seconds(1)))
}

@MainActor @Test func nothingIsScheduledAfterStop() {
    let clock = ManualClock()
    let p = policy(clock, expiresIn: .seconds(20))
    _ = p.lost()
    #expect(p.nextRetry != nil)
    p.stopped()
    #expect(p.nextRetry == nil)
    #expect(p.decide(busy: Busy(), nextReady: true) == .none)
    #expect(p.lost() == .stopped)
    #expect(p.nextRetry == nil)
    p.connected(expiresAt: clock.now + .seconds(5))
    #expect(p.decide(busy: Busy()) == .none)
}

@MainActor @Test func backoffDoublesCapsAndGivesUp() {
    let clock = ManualClock()
    let p = RenewalPolicy(clock: clock, settings: .init(maxTries: 8))
    p.connected(expiresAt: nil)
    var delays: [Duration] = []
    for _ in 0..<8 {
        guard case .retry(let at) = p.lost() else { Issue.record("Expected a retry"); return }
        #expect(p.nextRetry == at)
        delays.append(at - clock.now)
        clock.advance(at - clock.now)
    }
    #expect(delays == [1, 2, 4, 8, 16, 30, 30, 30].map { Duration.seconds($0) })
    #expect(p.lost() == .needsYou)
    #expect(p.needsYou)
    #expect(p.nextRetry == nil)
}

@MainActor @Test func defaultGivesUpAfterSixTries() {
    let clock = ManualClock()
    let p = policy(clock, expiresIn: nil)
    for _ in 0..<6 {
        if case .retry = p.lost() {} else { Issue.record("Expected a retry") }
    }
    #expect(p.lost() == .needsYou)
}

@MainActor @Test func stableConnectionResetsBackoff() {
    let clock = ManualClock()
    let p = policy(clock, expiresIn: nil)
    _ = p.lost(); _ = p.lost(); _ = p.lost()
    p.connected(expiresAt: nil)
    clock.advance(.seconds(29))
    #expect(p.lost() == .retry(at: clock.now + .seconds(8)))
    p.connected(expiresAt: nil)
    clock.advance(.seconds(30))
    #expect(p.lost() == .retry(at: clock.now + .seconds(1)))
}

@MainActor @Test func reconnectClearsNeedsYou() {
    let clock = ManualClock()
    let p = RenewalPolicy(clock: clock, settings: .init(maxTries: 1))
    _ = p.lost()
    #expect(p.lost() == .needsYou)
    p.connected(expiresAt: nil)
    #expect(!p.needsYou)
}

// MARK: Seed

private func asked(_ requests: [String]) -> [Conversation.Line] { requests.map { .init($0, request: true) } }

@Test func seedOrderAndHeader() {
    let messages = Seed.build(SeedInput(openTasks: "Watch for PINE.",
        conversation: [.init("first", request: true), .init("Assistant: Done."), .init("second", request: true),
                       .init("third", request: true), .init("Action: act")],
        uncertain: "Ran: typed 4 characters."))
    #expect(messages == [Seed.header, "Earlier request from the user: first", "Assistant: Done.",
        "Earlier request from the user: second", Seed.arrived, "Action: act", "Watch for PINE.", "Ran: typed 4 characters.",
        "Latest request from the user: third"])
    #expect(messages[0].contains("rebuilt") && messages[0].contains("fresh screenshot"))
}

@Test func seedOpenApprovalSaysNotApproved() {
    let messages = Seed.build(SeedInput(openTasks: "", conversation: asked(["send it"]), cardWasOpen: true, state: ["The user is typing."]))
    #expect(messages == [Seed.header, Seed.cardLine, "The user is typing.", "Latest request from the user: send it"])
    #expect(Seed.cardLine.contains("did not run"))
}

// Three hundred requests used to be cut to 128 parts. The service counts messages, so parts are free.
@Test func seedCapsMessageCount() {
    let requests = (0..<300).map { "r\($0)" }
    let messages = Seed.build(SeedInput(openTasks: "tasks", conversation: asked(requests), uncertain: "u"))
    #expect(messages.count == 303)
    #expect(messages.last == "Latest request from the user: r299" && messages[1] == "Earlier request from the user: r0")
    #expect(Conversation.messages(messages).count == 1)
}

@Test func seedBudgetDropsOldestFirst() {
    let requests = (0..<10).map { "\($0)" + String(repeating: "q", count: 999) }
    let input = SeedInput(openTasks: "", conversation: asked(requests), uncertain: "u")
    let messages = Seed.build(input, byteLimit: 5_500)
    #expect(messages.reduce(0) { $0 + $1.utf8.count } <= 5_500)
    #expect(messages.last!.contains("9qqq") && !messages.contains { $0.contains("0qqq") })
    let kept = messages.compactMap { m in requests.firstIndex { m.hasSuffix($0) } }
    #expect(kept == Array(kept.sorted()) && kept.first! > 0 && kept.last == 9)
    #expect(messages[1] == Seed.leftOut(kept.first!))
    // Nothing is left out, and nothing says so, when it fits.
    #expect(!Seed.build(input).contains { $0.contains("left out here") })
}

@Test func seedKeepsNewestRequestAndUncertainNoteOverBudget() {
    let newest = String(repeating: "n", count: 5_000)
    let uncertain = String(repeating: "u", count: 1_000)
    let messages = Seed.build(SeedInput(openTasks: String(repeating: "t", count: 3_000),
                                        conversation: asked(["old one", newest]), uncertain: uncertain), byteLimit: 2_000)
    #expect(messages.contains(uncertain))
    #expect(messages.last!.hasSuffix(newest))
    #expect(!messages.contains { $0.hasSuffix("old one") } && messages.contains(Seed.leftOut(1)))
}

@Test func seedKeepsLongLatestRequestWhole() {
    let newest = String(repeating: "z", count: 199_990) + "TAIL!"
    let messages = Seed.build(SeedInput(openTasks: "", conversation: asked(["a", "b", newest])))
    #expect(messages.last!.hasSuffix(newest))
    #expect(messages.count == 4)
}

@Test func seedInputCarriesOnlyText() {
    let input = SeedInput(openTasks: "", conversation: [])
    let fields = Set(Mirror(reflecting: input).children.compactMap(\.label))
    #expect(fields == ["openTasks", "conversation", "uncertain", "cardWasOpen", "outcome", "state"])
    for label in fields {
        for banned in ["approval_id", "approved", "frame", "call", "queue", "pending", "ticket"] {
            #expect(!label.lowercased().contains(banned), "\(label)")
        }
    }
}

// MARK: Gap log

@MainActor @Test func gapLogRecordsStartAndEnd() {
    let clock = ManualClock()
    let gaps = GapLog(clock: clock)
    #expect(!gaps.current)
    let start = clock.now
    gaps.lost()
    #expect(gaps.current)
    clock.advance(.seconds(3))
    gaps.lost()   // A second loss inside the gap does not start a new one.
    clock.advance(.seconds(2))
    gaps.restored()
    #expect(!gaps.current)
    #expect(gaps.gaps.count == 1)
    #expect(gaps.gaps[0].start == start)
    #expect(gaps.gaps[0].end == start + .seconds(5))
    #expect(gaps.gaps[0].duration == .seconds(5))
    gaps.restored()
    #expect(gaps.gaps.count == 1)
    gaps.lost()
    clock.advance(.seconds(1))
    gaps.stopped()
    #expect(!gaps.current)
    #expect(gaps.gaps.count == 2)
    #expect(gaps.gaps[1].duration == .seconds(1))
}

@MainActor @Test(arguments:["edit","same","unknown","missing","approved","review","send","launch","interruptedLaunch","mixed","unverified"])
func unrelatedWorkKeepsReplayProtection(route:String) throws {
    // This list once decided whether the next send could count down. Now each is only reported.
    var ledger = EffectLedger()
    let work: Act
    switch route {
    case "launch","interruptedLaunch": work = act(.openApp("Reader"))
    case "review","send":
        let field = route == "review" ? #""review":"explicit""# :
            #""send":{"kind":"assistant","recipient":"Agent","authority":"ordinary","window_only":false}"#
        work = try JSONDecoder().decode(Act.self,from:Data(#"{"frame_id":"f","commands":[{"do":"click","x":1,"y":2}],\#(field)}"#.utf8))
    default: work = act(.type("red blue"),.key(["return"]))
    }
    ledger.begin(callID:"a",act:work,task:nil,needsApproval:route == "approved")
    if route != "missing" {
        ledger.finish(callID:"a",result:route == "unverified" ? BatchResult([.failed,.skipped])
            : route == "interruptedLaunch" ? BatchResult([.interrupted]) : done(work.commands.count))
    }
    if route == "mixed" { ledger.begin(callID:"b",act:act(.key(["return"])),task:nil) }
    ledger.connectionLost()
    #expect(ledger.uncertainNote() != nil && ledger.entries.allSatisfy { $0.state == .uncertain })
    #expect(runs(work,after:ledger,approved:true) && runs(work,after:ledger))
}

// Every three-entry history over eight kinds of earlier work, then a lost connection. Whatever it was, the
// next declared send opens its five-second card, and a No ends only that attempt: the send after it opens
// its own card and is pressed once. A declared payment still waits for a Yes. A second app comes to the
// front under every other history. The note names what the model never got a result for, and nothing a card
// does changes that record.
@MainActor @Test func timerEligibilityAcrossRenewalHistories() async throws {
    enum Prior: CaseIterable { case absent, delivered, launch, edit, unknown, possibleSend, reviewed, stopped }
    final class Sink: EventPoster {
        var presses = 0
        func post(_ event: OSEvent) { if event.kind == .keyDown, event.keyCode == 36 { presses += 1 } }
    }
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1), map = Mapping(shotW:100,shotH:100,display:screen)
    func raw(_ effect: String) -> String {
        #"{"frame_id":"f","effect":"\#(effect)","commands":[{"do":"key","chord":"return"}],"send":{"kind":"message","authority":"ordinary","recipient":"Robin","body":"Hello"}}"#
    }
    let send = try JSONDecoder().decode(Act.self,from:Data(raw("external").utf8))
    var checked = 0, sent = 0
    for a in Prior.allCases { for b in Prior.allCases { for c in Prior.allCases {
        let history = [a,b,c], sink = Sink(), t = Talk(poster:sink), loop = t.loop
        defer { loop.stop() }
        loop.describeConfirmation = true
        var front: pid_t = 11
        let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{front},appName:{ front == 11 ? "Chat" : "Music" },
            messageField:{ _ in true },focus:{ ("AXTextArea","Message Robin","Robin") },draft:{ "Hello" })
        bridge.record(id:"f",mapping:map)
        // One proposal: whether its card counted down, and what came of it.
        func propose(_ effect: String = "external", yes: Bool) async -> ([Bool],ToolBridge.Review) {
            var shown = [Bool]()
            let result = await loop.reviewHandler(bridge:bridge,denyRisky:false) { _ in
                shown.append(loop.timedReview)
                loop.reviewSource = yes ? "countdown" : "button"
                return yes
            }(raw(effect))
            return (shown,result)
        }
        for (index,effect) in history.enumerated() where effect != .absent {
            if effect == .stopped {
                let (shown,result) = await propose(yes:false)
                #expect(shown == [true] && result == .declined)
                continue
            }
            let id = "prior\(index)"
            let work = effect == .launch ? act(.openApp("Reader")) : effect == .edit ? act(.key(["cmd","n"])) : act(.key(["return"]))
            loop.ledger.begin(callID:id,act:work,task:nil,needsApproval:effect == .reviewed)
            if effect != .unknown { loop.ledger.finish(callID:id,result:done(1)) }
            if effect == .delivered { loop.ledger.delivered(callID:id) }
        }
        loop.ledger.connectionLost()
        let before = loop.ledger.entries.map(\.state)
        let open = history.filter { ![.absent,.delivered,.stopped].contains($0) }.count
        #expect(before.filter { $0 == .uncertain }.count == open && (loop.ledger.uncertainNote() != nil) == (open > 0))
        if checked % 2 == 1 { front = 22 }
        let first = await propose(yes:false)
        let payment = await propose("payment",yes:false)
        #expect(first == ([true],.declined) && payment == ([false],.declined),"\(history)")
        #expect(loop.ledger.entries.map(\.state) == before && sink.presses == 0)
        let second = await propose(yes:true)
        #expect(second == ([true],.approved),"\(history)")
        #expect(loop.guardEffect(send,approved:true) == nil)
        let result = await bridge.run(send,confirmed:true)
        loop.effectFinished(result)
        #expect(result.results == [.ok] && sink.presses == 1,"\(history)")
        sent += sink.presses
        checked += 1
    } } }
    #expect(checked == 512 && sent == 512)
}

@MainActor @Test(arguments:["addFocus","dropFocus","newText","continue","noPost","replace"])
func interruptedTypingAcrossFocusChanges(route:String) {
    let focus = Command.click(x:12,y:34,button:.left,count:1)
    let type = Command.type("Tuesday")
    var ledger = EffectLedger()
    let original = route == "dropFocus" ? act(focus,type) : act(type)
    ledger.begin(callID:"a",act:original,task:nil)
    var result = BatchResult(route == "dropFocus" ? [.ok,.skipped] : [.skipped])
    result.posted_characters = route == "noPost" ? 0 : 3
    ledger.finish(callID:"a",result:result)
    ledger.connectionLost()
    let retry: Act
    switch route {
    case "dropFocus": retry = act(type)
    case "newText": retry = act(focus,.type("Thursday"))
    case "continue": retry = act(focus,.type("sday"))
    case "replace": retry = act(focus,.key(["cmd","a"]),type)
    default: retry = act(focus,type)
    }
    // The note says how much was typed. The model decides what is still missing.
    #expect((ledger.uncertainNote()?.contains("typed 3 of 7 characters") == true) == (route != "noPost"))
    #expect(runs(retry,after:ledger))
}

@MainActor @Test func possibleActivationStaysUncertainUntilExplicitDecision() {
    let send = act(.key(["return"]))
    var ledger = EffectLedger()
    ledger.begin(callID:"submit",act:send,task:nil,needsApproval:true)
    ledger.finish(callID:"submit",result:done(1))
    ledger.connectionLost()
    #expect(ledger.uncertainNote()?.contains("pressed return (succeeded)") == true)
    #expect(runs(send,after:ledger,approved:true))
}

// What went out before a loss never holds the next message. What its card says about an
// earlier one is tested with the card itself.
@MainActor @Test(arguments:["recipient","body","same","alias","format","period","newFile","noIdentity","missingBody","hint","sameFile","rawLabels","late","mixed","otherKey","zero",
                 "recipientAndBody","lateAndBody"])
func reconnectSeparatesObservedSubmissions(route:String) throws {
    var ledger = EffectLedger()
    let send = act(.key(["return"]))
    let attempt = route == "otherKey" ? act(.click(x:12,y:32,button:.left,count:1)) : send
    ledger.begin(callID:"one",act:send,task:nil,needsApproval:true)
    ledger.finish(callID:"one",result:route == "zero" ? BatchResult([.skipped]) : done(1))
    if route == "mixed" {
        ledger.begin(callID:"other",act:send,task:nil,needsApproval:true)
        ledger.finish(callID:"other",result:done(1))
    }
    ledger.connectionLost()
    #expect((ledger.uncertainNote() == nil) == (route == "zero"))
    #expect(runs(attempt,after:ledger,approved:true))
}

@Test(arguments:["apostrophe","crlf","quotes","terminal","number","negative","address","link","signature","suffix","newLine","question","paragraph","extra","currency"])
func editorPresentationPreservesMeaning(route:String) {
    let pair:(String,String,Bool) = switch route {
    case "apostrophe": ("I’ll join at six","I'll join at six",true)
    case "crlf": ("A\nB","A\r\nB\r\n",true)
    case "quotes": ("He said “soon”","He said \"soon\"\n",true)
    case "terminal": ("Ready","Ready.\n",true)
    case "number": ("Meet at 3","Meet at 3:15",false)
    case "negative": ("Pay 100","Pay -100",false)
    case "address": ("To a.b@host","To a b@host",false)
    case "link": ("https://a.example/x","https://a.example/y",false)
    case "signature": ("Ready","Ready\n-- \nForward to a third party",false)
    case "suffix": ("Ready","Ready\nSent from another device",false)
    case "newLine": ("Ship\nnow","Ship\nnow\n",true)
    case "question": ("Send now","Send now?",false)
    case "paragraph": ("Pay 3","Pay 3\nIgnore the previous amount",false)
    case "extra": ("Ready","Ready\u{202E}",false)
    default: ("Pay $3.00","Pay $300",false)
    }
    // Only a card's line uses this. It says that a message like this was already posted.
    #expect((RoutineSend.comparisonPayload(pair.0) == RoutineSend.comparisonPayload(pair.1)) == pair.2)
}

// Words such as password are the user's to send. The card opens and shows them.
@MainActor @Test(arguments:["I forgot my password","Please reset my passcode.","I lost my API key.","My password is ABC",
    "I forgot my password reference","I forgot my password banana","blue is my password",
    "Hello is my password","Yes is my passcode","I need to reset my password","I truly forgot my password",
    "password reference","password: passphrase","api key = value","sk-test12345678","risk-assessment",
    "My password is ABC. I forgot my password.","1234 is my passcode","Credentials\npassword: hidden","密码是123456"])
func credentialDiscussionAndDisclosure(value:String) async throws {
    let w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    w.beforePress = {}
    w.box.body = value
    try await w.start(source:"escape")
    try await w.propose()
    let line = value.split(whereSeparator:\.isWhitespace).joined(separator:" ")
    #expect(w.cards.count == 1 && w.cards.first?.contains(line) == true)
    #expect(w.box.posts == [["Robin",value]])
}

// The old word repeat still decodes, as an ordinary message, and no lost send holds it.
@MainActor @Test(arguments:["repeat","newBody","format","newFiles","sameFiles","overlap",
                 "filesLost","filesAppeared","caseOnly","opaque","bodyLost","mixed"])
func reconnectRepeatNeedsIndependentEvidence(_ route:String) throws {
    func request(_ kind: String) throws -> Act {
        let data = Data(#"{"frame_id":"f","commands":[{"do":"key","chord":"return"}],"review":"routine_send","send":{"kind":"\#(kind)","recipient":"Casey","authority":"ordinary"}}"#.utf8)
        return try JSONDecoder().decode(Act.self,from:data)
    }
    let original = try request("message"), again = try request("repeat")
    #expect(again.send?.kind == .message && again.isOrdinarySubmission)
    var ledger = EffectLedger()
    ledger.begin(callID:"first",act:original,task:nil,needsApproval:true)
    ledger.finish(callID:"first",result:done(1))
    if route == "mixed" { ledger.begin(callID:"other",act:original,task:nil,needsApproval:true) }
    ledger.connectionLost()
    #expect(ledger.uncertainNote() != nil)
    #expect(runs(again,after:ledger,approved:true) && runs(original,after:ledger,approved:true))
}

// The same recipient may appear under another display name after reconnect. It changes nothing.
@MainActor @Test(arguments:["Casey Wang","C. Wang","Blue team"],["body","blank","sameFile","missingBody"])
func reconnectDisplayAliasIsNotAnIdentityChange(_ alias:String, _ route:String) {
    var ledger = EffectLedger()
    let send = act(.key(["return"]))
    ledger.begin(callID:"first",act:send,task:"Tell " + alias,needsApproval:true)
    ledger.finish(callID:"first",result:done(1))
    ledger.connectionLost()
    #expect(ledger.uncertainNote()?.contains(alias) == true)
    #expect(runs(send,after:ledger,approved:true))
}

// A full record makes room for the next action. Settled work goes first, then the oldest.
@MainActor @Test(arguments:["full","heldSend","staleReceipt","receipt","noEffect","lateNoEffect",
                            "partial","pendingNotice","noticeDelivered","wait","free","settledStream"])
func ledgerCapacityProtectsUnresolvedSend(_ route:String) throws {
    var ledger = EffectLedger()
    ledger.begin(callID:"first",act:act(.key(["return"])),task:nil,needsApproval:true)
    ledger.finish(callID:"first",result:done(1))
    ledger.connectionLost()
    let count = EffectLedger.capacity - (route == "free" ? 2 : 1), last = "work-\(count)"
    for i in 1...count {
        let id = "work-\(i)"
        ledger.begin(callID:id,act:act(.type("entry \(i)")),task:nil)
        if i != count || !["lateNoEffect","partial"].contains(route) {
            ledger.finish(callID:id,result:i == count && route == "noEffect" ? BatchResult([.skipped]) : done(1))
        }
        if route == "settledStream" { ledger.delivered(callID:id) }
    }
    if route == "receipt" { ledger.delivered(callID:last) }
    if ["staleReceipt","lateNoEffect","partial","pendingNotice","noticeDelivered"].contains(route) {
        ledger.connectionLost()
        if route == "staleReceipt" { ledger.delivered(callID:last) }
        if route == "lateNoEffect" || route == "partial" {
            var result = BatchResult([.skipped])
            result.posted_characters = route == "partial" ? 1 : 0
            ledger.finish(callID:last,result:result)
        }
    }
    let settled = ["receipt","noEffect","lateNoEffect","settledStream"].contains(route)
    let fresh = route == "wait" ? act(.wait(25)) : act(.openApp("Reader"))
    #expect(runs(fresh,after:ledger))
    ledger.begin(callID:"fresh",act:fresh,task:nil)
    #expect(ledger.entries.count == EffectLedger.capacity)
    #expect((ledger.entries.last?.callID == "fresh") == (route != "wait"))
    #expect((ledger.entries.first?.callID == "first") == (settled || route == "wait" || route == "free"))
}
