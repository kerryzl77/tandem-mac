// All deadlines are absolute so queuing the sleeper never extends a timeout.
@MainActor package protocol SessionClock {
    var now: ContinuousClock.Instant { get }
    func sleep(until deadline: ContinuousClock.Instant) async throws
}

package struct SystemSessionClock: SessionClock {
    package init() {}
    package var now: ContinuousClock.Instant { .now }
    package func sleep(until deadline: ContinuousClock.Instant) async throws {
        try await Task.sleep(until:deadline,clock:.continuous)
    }
}
