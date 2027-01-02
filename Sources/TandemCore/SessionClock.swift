// All deadlines are absolute so queuing the sleeper never extends a timeout.
@MainActor package protocol SessionClock {
    var now: ContinuousClock.Instant { get }
    func sleep(until deadline: ContinuousClock.Instant) async throws
    // How long the Mac has been asleep in all. It grows only while it sleeps, however late a timer fires.
    var slept: Duration { get }
}
package extension SessionClock {
    var slept: Duration { .zero }
}

package struct SystemSessionClock: SessionClock {
    package init() {}
    package var now: ContinuousClock.Instant { .now }
    package func sleep(until deadline: ContinuousClock.Instant) async throws {
        try await Task.sleep(until:deadline,clock:.continuous)
    }
    // One clock goes on during sleep and the other stands still.
    private static let begun = (ContinuousClock.now,SuspendingClock.now)
    package var slept: Duration { (ContinuousClock.now - Self.begun.0) - (SuspendingClock.now - Self.begun.1) }
}
