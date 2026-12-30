import Testing
@testable import TandemLive

@Test func reviewSamplesRejectCachedOrFrozenSilence() {
    var samples = ReviewSamples()
    #expect(samples.fresh(0,timestamp:10,duration:1) == 0)
    #expect(samples.fresh(0,timestamp:10,duration:1) == nil)
    #expect(samples.fresh(0,timestamp:20,duration:1) == nil)
    #expect(samples.fresh(0.1,timestamp:30,duration:2) == 0.1)
    #expect(samples.fresh(0,timestamp:20,duration:1) == nil)
    #expect(samples.fresh(0,timestamp:40,duration:nil) == 0)
    #expect(samples.fresh(0,timestamp:40,duration:nil) == nil)
    #expect(samples.fresh(.nan,timestamp:50,duration:nil) == nil)
}
