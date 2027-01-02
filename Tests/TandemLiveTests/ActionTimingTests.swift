import Testing
@testable import TandemLive

// Detect a silent increase in the existing quiet-turn fallback, even if
// the expression that waits on the deadline stays identical.
@MainActor @Test func speechFallbackDoesNotGetLonger() {
    #expect(LiveBrain.handoffQuiet <= .seconds(4))
}
