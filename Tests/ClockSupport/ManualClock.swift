import TandemCore

@MainActor package final class ManualClock: SessionClock {
    package init() {}
    package private(set) var now = ContinuousClock.now
    private var nextID = 0
    private var timers = [Int:(ContinuousClock.Instant, AsyncStream<Void>.Continuation)]()

    package func sleep(until deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        guard deadline > now else { return }
        nextID += 1
        let id = nextID
        let (stream, wake) = AsyncStream<Void>.makeStream()
        timers[id] = (deadline,wake)
        defer { timers[id] = nil }
        // Finishing the stream and cancelling the waiting task both unblock next().
        for await _ in stream {}
        try Task.checkCancellation()
    }

    package func advance(_ duration: Duration) {
        precondition(duration >= .zero)
        now += duration
        for (deadline,wake) in timers.values where deadline <= now { wake.finish() }
    }

    // The Mac sleeps. Time passes and no timer fires before it wakes.
    package private(set) var slept = Duration.zero
    package func suspend(_ duration: Duration) {
        slept += duration
        advance(duration)
    }

    package func waiting(in duration: Duration) -> Bool {
        timers.values.contains { $0.0 == now + duration }
    }
}
