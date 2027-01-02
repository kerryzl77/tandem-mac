import AppKit
import ClockSupport
import Testing
@testable import TandemApp

@Test @MainActor func reviewCancellationOnPressBeforeRelease() throws {
    let bubble = Bubble()
    let no = try #require(bubble.views[1].subviews.compactMap { $0 as? NSButton }.first { $0.title == "No" })
    // sendAction returns the previous event mask. No window display or physical input.
    let previous = NSEvent.EventTypeMask(rawValue:UInt64(no.sendAction(on:.leftMouseDown)))
    #expect(previous.contains(.leftMouseDown))
    #expect(!previous.contains(.leftMouseUp))
}

// A Yes the user types on a timed card sends now. That card has no Yes button, so a yes from one approves
// nothing and disarms the timer.
// On a payment or deletion card the end of a countdown and Tab are no answer.
@Test(arguments:["hidden", "typed", "button", "interrupted"])
@MainActor func timedReviewRejectsManualApproval(_ mode: String) async throws {
    let clock = ManualClock(), decision = Decision(clock:clock)
    let task = Task { await decision.ask(countdown:{ _ in mode != "hidden" }) }
    defer { task.cancel() }
    for _ in 0..<5000 where !clock.waiting(in:.seconds(1)) { await Task.yield() }
    try #require(clock.waiting(in:.seconds(1)))
    if mode == "typed" || mode == "hidden" { decision.respond(" YES ") }
    else { decision.resolve(true,source:mode == "button" ? .button : .interrupted) }
    try #require(!decision.pending)
    #expect(await task.value == (mode == "typed" || mode == "hidden"))
    #expect(decision.source == (mode == "typed" || mode == "hidden" ? .typed : .interrupted))
    for source in [Decision.Source.countdown,.tab] {
        let payment = Task { await decision.ask() }
        for _ in 0..<5000 where !decision.pending { await Task.yield() }
        decision.resolve(true,source:source)
        #expect(await payment.value == false)
    }
    let manual = Task { await decision.ask() }
    defer { manual.cancel() }
    for _ in 0..<5000 where !decision.pending { await Task.yield() }
    try #require(decision.pending)
    decision.respond("yes")
    #expect(await manual.value)
    #expect(decision.source == .typed)
}

@Test(arguments:["no", "Change the recipient"])
@MainActor func timedReviewStillAcceptsCorrections(_ text: String) async throws {
    let decision = Decision(clock:ManualClock())
    let task = Task { await decision.ask(countdown:{ _ in true }) }
    defer { task.cancel() }
    for _ in 0..<5000 where !decision.pending { await Task.yield() }
    try #require(decision.pending)
    decision.respond(text)
    #expect(await task.value == false)
    #expect(decision.source == .typed)
}
