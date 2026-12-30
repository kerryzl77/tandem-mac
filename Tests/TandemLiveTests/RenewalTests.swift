import ClockSupport
import Foundation
import Testing
import TandemCore
import TandemInput
@testable import TandemSession

private func act(_ commands: Command...) -> Act { Act(frameID: "f_1", commands: commands) }
private func done(_ count: Int, posted: Int? = nil) -> BatchResult {
    var result = BatchResult(Array(repeating: .ok, count: count))
    result.posted_characters = posted
    return result
}

// MARK: Effect ledger

@Test func draftUncertaintyKeepsReplayGuardAndBlocksUnknownActivations() {
    let click = Command.click(x:10,y:20,button:.left,count:1)
    let draft = act(click,.key(["cmd","a"]),.type("Thanks"))
    func afterLoss(_ action: Act, role: String = "AXTextField", approval: Bool = false,
                   completed: Bool = true) -> EffectLedger {
        var ledger = EffectLedger()
        ledger.begin(callID:"edit",act:action,task:nil,needsApproval:approval)
        if completed {
            var result = done(action.commands.count)
            result.click = ClickTarget(app:"Chat",window:"Thread",role:role,label:"Message Alex",windowID:1)
            ledger.finish(callID:"edit",result:result)
        }
        ledger.connectionLost()
        return ledger
    }
    var ledger = afterLoss(draft)
    #expect(!ledger.blocksTimedSend)
    #expect(ledger.uncertainNote() != nil)
    if case .refuse = ledger.check(act:draft) {} else { Issue.record("Must not retype on reconnect") }
    #expect(afterLoss(draft,role:"AXButton").blocksTimedSend)
    #expect(afterLoss(draft,approval:true).blocksTimedSend)
    #expect(afterLoss(draft,completed:false).blocksTimedSend)
    #expect(!afterLoss(act(.type("Thanks"))).blocksTimedSend)
    #expect(afterLoss(act(.type("Thanks\n"))).blocksTimedSend)
    let paragraphs = act(.type("First\n\nSecond"))
    var pasted = afterLoss(paragraphs)
    #expect(!pasted.blocksTimedSend)
    if case .refuse = pasted.check(act:paragraphs) {} else { Issue.record("Must not paste twice") }
    #expect(afterLoss(paragraphs,completed:false).blocksTimedSend)
    #expect(afterLoss(act(.type("First\tSecond"))).blocksTimedSend)
    #expect(afterLoss(act(.type("First\nSecond"),.key(["return"]))).blocksTimedSend)
    #expect(afterLoss(act(.type("Thanks"),.key(["return"]))).blocksTimedSend)
    #expect(afterLoss(act(click)).blocksTimedSend)
    #expect(afterLoss(act(.key(["return"]),.type("Thanks"))).blocksTimedSend)
}

@Test func keyPressLostBeforeResultIsRefusedOnceThenAllowed() {
    var ledger = EffectLedger()
    let save = act(.key(["cmd", "s"]))
    ledger.begin(callID: "a", act: save, task: "Save the draft")
    ledger.connectionLost()

    guard case .refuse(let note) = ledger.check(act: act(.key(["cmd", "s"]))) else {
        Issue.record("The same act must be refused once"); return
    }
    #expect(note.contains("may already have happened"))
    #expect(note.contains("fresh screenshot"))
    #expect(ledger.check(act: save) == .allow)
    #expect(ledger.check(act: save) == .allow)
}

@Test func differentActIsAllowedRightAway() {
    var ledger = EffectLedger()
    ledger.begin(callID: "a", act: act(.key(["cmd", "s"])), task: nil)
    ledger.connectionLost()
    #expect(ledger.check(act: act(.key(["cmd", "z"]))) == .allow)
    // The same commands in another order are a different act.
    ledger.begin(callID: "b", act: act(.type("hi"), .key(["return"])), task: nil)
    ledger.connectionLost()
    #expect(ledger.check(act: act(.key(["return"]), .type("hi"))) == .allow)
}

@Test func frameIDDoesNotMatter() {
    var ledger = EffectLedger()
    ledger.begin(callID: "a", act: Act(frameID: "f_old", commands: [.key(["return"])]), task: nil)
    ledger.connectionLost()
    if case .refuse = ledger.check(act: Act(frameID: "f_new", commands: [.key(["return"])])) {} else {
        Issue.record("A new frame id must not hide the uncertain effect")
    }
}

@Test func approvalEffectStaysBlockedUntilNewApproval() {
    var ledger = EffectLedger()
    let send = act(.click(x: 10, y: 20, button: .left, count: 1))
    ledger.begin(callID: "a", act: send, task: "Reply", needsApproval: true)
    ledger.connectionLost()

    guard case .refuse(let first) = ledger.check(act: send) else { Issue.record("Expected refusal"); return }
    #expect(first.contains("new approval"))
    guard case .requireApproval(let second) = ledger.check(act: send) else {
        Issue.record("Expected a new approval requirement"); return
    }
    #expect(second.contains("new approval"))
    guard case .requireApproval = ledger.check(act: send) else { Issue.record("Still blocked"); return }
    ledger.approved(act: send)
    #expect(ledger.check(act: send) == .allow)
}

@Test func deliveredBatchIsNotUncertain() {
    var ledger = EffectLedger()
    let type = act(.type("hello"))
    ledger.begin(callID: "a", act: type, task: nil)
    ledger.finish(callID: "a", result: done(1, posted: 5))
    ledger.delivered(callID: "a")
    ledger.connectionLost()
    #expect(ledger.check(act: type) == .allow)
    #expect(ledger.uncertainNote() == nil)
}

@Test func finishedButUndeliveredIsUncertain() {
    var ledger = EffectLedger()
    let type = act(.type("hello"))
    ledger.begin(callID: "a", act: type, task: nil)
    ledger.finish(callID: "a", result: done(1, posted: 5))
    ledger.connectionLost()
    if case .refuse = ledger.check(act: type) {} else { Issue.record("Undelivered result must be uncertain") }
}

@Test func batchWithNoEffectIsNotUncertain() {
    var ledger = EffectLedger()
    let type = act(.type("hello"))
    ledger.begin(callID: "a", act: type, task: nil)
    ledger.finish(callID: "a", result: BatchResult([.stale]))
    ledger.begin(callID: "b", act: act(.wait(500)), task: nil)
    ledger.connectionLost()
    #expect(ledger.check(act: type) == .allow)
    #expect(ledger.check(act: act(.wait(500))) == .allow)
    #expect(ledger.uncertainNote() == nil)
}

@Test func lateDeliveryFromOldConnectionIsIgnored() {
    var ledger = EffectLedger()
    let type = act(.type("hello"))
    ledger.begin(callID: "a", act: type, task: nil)
    ledger.finish(callID: "a", result: done(1))
    ledger.connectionLost()
    ledger.delivered(callID: "a")
    if case .refuse = ledger.check(act: type) {} else { Issue.record("Old call id must not clear uncertainty") }
}

@Test func uncertainNoteKeepsOnlyTheTypedTail() {
    var ledger = EffectLedger()
    let secret = "PRIVATE-START-" + String(repeating: "x", count: 40) + "ends-with-TAIL-0123456789"
    ledger.begin(callID: "a", act: act(.type(secret), .click(x: 812, y: 455, button: .left, count: 2)),
                 task: "Write the note")
    var partial = BatchResult([.interrupted, .skipped])
    partial.posted_characters = 30
    ledger.finish(callID: "a", result: partial)
    ledger.begin(callID: "b", act: act(.key(["cmd", "return"])), task: nil)
    let other = "OTHER-PRIVATE-" + String(repeating: "w", count: 30) + "-and-the-last-part-1234"
    ledger.begin(callID: "c", act: act(.type(other)), task: nil)
    ledger.connectionLost()

    let note = try! #require(ledger.uncertainNote())
    // A partial post shows the end of what was posted.
    let posted = String(secret.prefix(30))
    #expect(note.contains(String(posted.suffix(24))))
    #expect(!note.contains(String(posted.suffix(25))))
    #expect(note.contains("30 of \(secret.count) characters"))
    // With no result, the end of the whole text.
    #expect(note.contains(String(other.suffix(24))))
    #expect(!note.contains(String(other.suffix(25))))
    #expect(!note.contains("PRIVATE"))
    #expect(note.contains("double click"))
    #expect(!note.contains("812") && !note.contains("455"))
    #expect(note.contains("cmd+return"))
    #expect(!note.contains("\"a\"") && !note.contains("call"))
    #expect(note.count <= EffectLedger.noteLimit)
}

@Test func uncertainNoteIsBounded() {
    var ledger = EffectLedger()
    for index in 0..<100 {
        ledger.begin(callID: "c\(index)", act: act(.type(String(repeating: "y", count: 500))),
                     task: String(repeating: "t", count: 300))
    }
    ledger.connectionLost()
    #expect(ledger.entries.count == EffectLedger.capacity)
    let note = try! #require(ledger.uncertainNote())
    #expect(note.count <= EffectLedger.noteLimit)
    #expect(note.contains("more"))
}

// The same work in another shape is held once. Different work never is.
@Test(arguments: [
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
    let retry = Act(frameID: "f_2", commands: again)
    if held {
        guard case .refuse = ledger.check(act: retry) else { Issue.record("Expected one hold"); return }
    }
    #expect(ledger.check(act: retry) == .allow)
    #expect(ledger.check(act: act(.type("world"))) == .allow)
}

// A shorter leading part is held once like anything else. Only the whole act needs the new Yes.
@Test func onlyTheWholeApprovedActNeedsANewYes() {
    var ledger = EffectLedger()
    let send = act(.type("pay"), .key(["return"])), part = act(.type("pay"))
    let more = act(.type("pa"), .wait(5), .type("y"), .key(["return"]), .key(["escape"]))
    ledger.begin(callID: "a", act: send, task: nil, needsApproval: true)
    ledger.connectionLost()
    guard case .refuse(let note) = ledger.check(act: part, callID: "b") else { Issue.record("Expected a hold"); return }
    #expect(!note.contains("approval"))
    #expect(ledger.check(act: part) == .allow)
    ledger.approved(act: part)                    // A Yes for the part is not a Yes for the whole.
    for whole in [send, more] {
        guard case .requireApproval = ledger.check(act: whole) else { Issue.record("Expected a new Yes"); return }
    }
    ledger.approved(act: more)
    #expect(ledger.check(act: send) == .allow)
    ledger.connectionLost()                       // Nothing showed the refusal arrived, so that Yes is void too.
    guard case .refuse(let again) = ledger.check(act: send) else { Issue.record("Expected a hold"); return }
    #expect(again.contains("needs a new approval"))
    guard case .requireApproval = ledger.check(act: send) else { Issue.record("Expected a new Yes"); return }
}

@Test func theNoteSeparatesWhatRanFromWhatIsUnknown() {
    var ledger = EffectLedger()
    ledger.begin(callID: "a", act: act(.type("hello")), task: nil)
    ledger.finish(callID: "a", result: done(1, posted: 5))
    var ran = ledger
    ran.connectionLost()
    #expect(ran.uncertainNote() == "Ran on this Mac; you may not have received the result: typed 5 characters ending “hello” (succeeded). "
        + "Look at the new screenshot before repeating.")
    ledger.delivered(callID: "a")
    ledger.begin(callID: "b", act: act(.key(["return"])), task: nil)
    var unknown = ledger
    unknown.connectionLost()
    #expect(unknown.uncertainNote() == "Outcome unknown, even to this Mac: pressed return. "
        + "Look at the new screenshot and do only what is still missing.")
    ledger.finish(callID: "b", result: done(1))
    ledger.begin(callID: "c", act: act(.type("world")), task: nil, needsApproval: true)
    ledger.finish(callID: "c", result: done(1))
    ledger.begin(callID: "d", act: act(.scroll(x: 1, y: 1, dx: 0, dy: 5)), task: nil)
    ledger.connectionLost()
    #expect(ledger.uncertainNote() == """
        Ran on this Mac; you may not have received the result:
        pressed return (succeeded).
        typed 5 characters ending “world” (succeeded). It needed approval, which is now void.
        Look at the new screenshot before repeating.
        Outcome unknown, even to this Mac: a scroll. Look at the new screenshot and do only what is still missing.
        """)
}

// Settled entries make room first. A refusal nothing has shown to arrive is not settled.
@Test func aHeldActionOutlivesManySettledOnes() {
    var ledger = EffectLedger()
    ledger.begin(callID: "a", act: act(.type("hello")), task: nil)
    ledger.connectionLost()
    guard case .refuse = ledger.check(act: act(.type("hello")), callID: "b") else { Issue.record("Expected a hold"); return }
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

@Test func seedOrderAndHeader() {
    let messages = Seed.build(SeedInput(openTasks: "Watch for PINE.", requests: ["first", "second", "third"],
                                        uncertain: "Unsure: typed 4 characters.", approvalWasOpen: false))
    #expect(messages.count == 6)
    #expect(messages[0].contains("rebuilt"))
    #expect(messages[0].contains("fresh screenshot"))
    #expect(messages[0].contains("void"))
    #expect(!messages[0].contains("not approved"))
    #expect(messages[1] == "Unsure: typed 4 characters.")
    #expect(messages[2].contains("Watch for PINE."))
    #expect(messages[3].hasSuffix("first"))
    #expect(messages[4].hasSuffix("second"))
    #expect(messages[5].hasSuffix("third"))
    #expect(messages[5].hasPrefix("Latest"))
}

@Test func seedOpenApprovalSaysNotApproved() {
    let messages = Seed.build(SeedInput(openTasks: "", requests: ["send it"], uncertain: nil, approvalWasOpen: true))
    #expect(messages[0].contains("was not approved"))
    #expect(messages[0].contains("new request"))
    #expect(messages.count == 2)
}

@Test func seedCapsMessageCount() {
    let requests = (0..<300).map { "r\($0)" }
    let messages = Seed.build(SeedInput(openTasks: "tasks", requests: requests, uncertain: "u", approvalWasOpen: false))
    #expect(messages.count == 128)
    #expect(messages.last!.hasSuffix("r299"))
    #expect(messages.contains { $0.hasSuffix("r175") })
    #expect(!messages.contains { $0.hasSuffix("r174") })
    #expect(messages[1] == "u")
}

@Test func seedBudgetDropsOldestFirst() {
    let requests = (0..<10).map { "\($0)" + String(repeating: "q", count: 999) }
    let messages = Seed.build(SeedInput(openTasks: "", requests: requests, uncertain: "u", approvalWasOpen: false),
                              characterBudget: 4_500)
    #expect(messages.reduce(0) { $0 + $1.count } <= 4_500)
    #expect(messages.last!.contains("9qqq"))
    #expect(!messages.contains { $0.contains("0qqq") })
    let kept = messages.compactMap { m in requests.firstIndex { m.hasSuffix($0) } }
    #expect(kept == Array(kept.sorted()))
    #expect(kept.first! > 0 && kept.last == 9)
}

@Test func seedKeepsNewestRequestAndUncertainNoteOverBudget() {
    let newest = String(repeating: "n", count: 5_000)
    let uncertain = String(repeating: "u", count: 1_000)
    let messages = Seed.build(SeedInput(openTasks: String(repeating: "t", count: 3_000),
                                        requests: ["old one", newest], uncertain: uncertain, approvalWasOpen: false),
                              characterBudget: 2_000)
    #expect(messages.contains(uncertain))
    #expect(messages.last!.hasSuffix(newest))
    #expect(!messages.contains { $0.hasSuffix("old one") })
}

@Test func seedKeepsLongLatestRequestWhole() {
    let newest = String(repeating: "z", count: 4_990) + "TAIL!"
    let messages = Seed.build(SeedInput(openTasks: "", requests: ["a", "b", newest], uncertain: nil, approvalWasOpen: false))
    #expect(messages.last!.hasSuffix(newest))
    #expect(messages.count == 4)
}

@Test func seedInputCarriesOnlyText() {
    let input = SeedInput(openTasks: "", requests: [], uncertain: nil, approvalWasOpen: false)
    let fields = Set(Mirror(reflecting: input).children.compactMap(\.label))
    #expect(fields == ["openTasks", "requests", "uncertain", "approvalWasOpen"])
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
