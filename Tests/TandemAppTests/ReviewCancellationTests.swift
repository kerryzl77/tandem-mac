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

@Test @MainActor func reviewCancellationAtZero() async throws {
    for mode in ["quiet", "voice", "button", "stalled"] {
        let clock = ManualClock()
        let decision = Decision(clock:clock)
        let mic = ReviewAudio()
        var fallbacks = 0
        let task = Task {
            await decision.ask { remaining in
                if remaining == 0 { return await mic.quietThroughDeadline(clock:clock) }
                return mic.quiet(at:clock.now)
            } fallback: { fallbacks += 1 }
        }
        defer { task.cancel() }
        func waitForSleep(_ duration: Duration) async throws {
            for _ in 0..<5000 {
                if clock.waiting(in:duration) { return }
                await Task.yield()
            }
            throw CancellationError()
        }
        for _ in 0..<Decision.seconds {
            try await waitForSleep(.seconds(1))
            clock.advance(.milliseconds(950))
            mic.observe(0,started:clock.now,decision:decision)
            clock.advance(.milliseconds(50))
        }
        // The last quiet level was 50 ms old when the countdown reached zero.
        try await waitForSleep(.milliseconds(10))
        #expect(decision.pending)
        switch mode {
        case "button": decision.resolve(false,source:.button)
        case "voice":
            mic.observe(0.1,started:clock.now,decision:decision)
            #expect(mic.interrupted)
        case "quiet": mic.observe(0,started:clock.now,decision:decision)
        default:
            // A late callback for a request made before zero cannot authorize.
            mic.observe(0,started:clock.now - .milliseconds(1),decision:decision)
            clock.advance(.milliseconds(10))
            try await waitForSleep(.milliseconds(10))
            clock.advance(.milliseconds(190))
            try await waitForSleep(.seconds(Decision.explicitSeconds))
            #expect(decision.pending)
            decision.respond("no")
        }
        clock.advance(.milliseconds(10))
        #expect(await task.value == (mode == "quiet"))
        #expect(fallbacks == (mode == "stalled" ? 1 : 0))
        if mode == "voice" { #expect(decision.source == .voice) }
        if mode == "button" { #expect(decision.source == .button) }
    }
}

@Test(arguments:["hidden", "missing audio", "button"])
@MainActor func timedReviewRejectsManualApproval(_ mode: String) async throws {
    let clock = ManualClock(), decision = Decision(clock:clock), mic = ReviewAudio()
    let task = Task {
        await decision.ask(countdown:{ _ in mic.quiet(at:clock.now) },visible:{ mode != "hidden" })
    }
    defer { task.cancel() }
    let next: Duration = mode == "hidden" ? .milliseconds(16) : .seconds(1)
    for _ in 0..<5000 where !clock.waiting(in:next) { await Task.yield() }
    try #require(clock.waiting(in:next))
    if mode == "button" { decision.resolve(true,source:.button) }
    else { decision.respond(" YES ") }
    // A rejected shortcut must also disarm the automatic send.
    try #require(!decision.pending)
    #expect(await task.value == false)
    #expect(decision.source == .interrupted)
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
