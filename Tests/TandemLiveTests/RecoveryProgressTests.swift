import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// Two cancelled cards, a connection loss and a fresh untagged instruction.
// A previous interrupted submission can leave a separate, uncertain outcome.
@MainActor @Test(arguments:[false,true], ["same","opaque","otherApp"])
func freshSendAfterTwoStopsAndReconnect(interrupted: Bool, surface: String) async throws {
    let w = Withdrawal(readable:surface != "opaque"), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:"voice",request:interrupted ? "Send the earlier note." : "Send Robin: Hello")
    if interrupted {
        let raw = #"{"frame_id":"old","commands":[{"do":"key","chord":"return"}],"effect":"external","send":{"kind":"message","recipient":"Earlier","authority":"ordinary"}}"#
        let prior = try JSONDecoder().decode(Act.self,from:Data(raw.utf8))
        try #require(t.loop.guardEffect(prior,approved:true) == nil)
        t.loop.effectFinished(BatchResult([.interrupted]))
        try await t.drop()
        t.line.legacyActions = false
        try #require(t.loop.ledger.uncertainNote() != nil)
        try await t.loop.submit("Send Robin: Hello")
        try await t.look("first")
    }
    var timers = [Int]()
    var withdraw = true
    t.decide = t.loop.reviewHandler(bridge:w.bridge,denyRisky:false) { _ in
        timers.append(t.loop.timedReview ? t.loop.reviewSeconds : 0)
        #expect(w.box.posts.isEmpty)
        t.clock.advance(.seconds(withdraw ? 1 : t.loop.reviewSeconds))
        t.loop.reviewSource = withdraw ? "voice" : "countdown"
        return !withdraw
    }
    for index in 1...2 {
        if index == 2 {
            try await t.loop.submit("Send the same message again.")
            try await t.look("second")
        }
        try await w.propose()
        try #require(timers == Array(repeating:5,count:index), "Attempt \(index): \(w.verdict)")
        try #require(w.box.posts.isEmpty)
        try await w.answer("Cancelled.")
    }
    try await t.drop()
    t.line.legacyActions = false
    withdraw = false
    t.clock.advance(.seconds(6))
    try await t.drain()
    try #require(timers == [5,5] && w.box.posts.isEmpty)
    if surface == "otherApp" {
        w.box.app = "Workbench"
        w.box.pid = 23
    }
    try await t.say(surface == "otherApp" ? "Send it from Workbench." : "Send it now.")
    t.delegate("fresh")
    try await t.look("fresh")
    let start = t.clock.now
    try await w.propose(key:surface == "otherApp" ? "return" : nil)
    #expect(timers == [5,5,5], "\(w.verdict)")
    #expect(t.clock.now - start == .seconds(5))
    #expect(w.box.posts == [["Robin","Hello"]])
    try await t.look("after")
    #expect(timers.count == 3 && w.box.posts.count == 1)
    await t.finish()
}
