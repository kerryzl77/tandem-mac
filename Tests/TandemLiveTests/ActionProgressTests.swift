import Foundation
import Testing
@testable import TandemInput
@testable import TandemCore
@testable import TandemLive
@testable import TandemSession

// A result from another app may be unknown. It must not change the next
// request's first attempt. Count the receiver separately from the decision.
@MainActor @Test(arguments:["clean","lost","interrupted","cancelled"], ["click","return","cmd+return"])
func firstFreshRequestAlwaysGetsItsTimer(history:String, action:String) async throws {
    let w = Withdrawal(readable:false), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:"voice",request:"Send the first message")
    if history == "cancelled" {
        try await w.propose()
        try #require(w.cards.count == 1 && w.box.posts.isEmpty)
        try await w.turn("stop","Stop.")
        try await w.answer("Cancelled.")
    } else if history != "clean" {
        let raw = #"{"frame_id":"old","commands":[{"do":"key","chord":"return"}],"effect":"external","send":{"kind":"message","recipient":"Earlier","authority":"ordinary"}}"#
        let prior = try JSONDecoder().decode(Act.self,from:Data(raw.utf8))
        try #require(t.loop.guardEffect(prior,approved:true) == nil)
        t.loop.effectFinished(BatchResult([history == "lost" ? .ok : .interrupted]))
        try await t.drop()
        t.line.legacyActions = false
        try #require(t.loop.ledger.uncertainNote() != nil)
    }
    try #require(w.box.posts.isEmpty)
    if history != "cancelled" {
        w.box.app = "Workbench"
        w.box.pid = 23
        w.box.to = "Other"
        w.box.body = "Prepare the report"
    }
    try await w.turn("next",history == "cancelled" ? "Go ahead again." : "Submit the new draft in the other app.")
    let frame = "f_\(t.line.frames)"
    w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:w.screen))
    let command:Object = action == "click" ? ["do":"click","x":60,"y":30] : ["do":"key","chord":action]
    let send:Object = ["kind":history == "cancelled" ? "message" : "assistant","authority":"ordinary","recipient":w.box.to]
    let packet:Object = ["frame_id":frame,"commands":[command],"effect":"external","send":send]
    var shown = 0
    t.decide = t.loop.reviewHandler(bridge:w.bridge,denyRisky:false) { _ in
        shown += 1
        #expect(t.loop.timedReview)
        #expect(w.box.posts.isEmpty)
        t.clock.advance(.seconds(t.loop.reviewSeconds))
        t.loop.reviewSource = "countdown"
        return true
    }
    let start = t.clock.now
    try await t.plain("fresh",arguments:String(decoding:JSONSerialization.data(withJSONObject:packet),as:UTF8.self))
    #expect(shown == 1)
    #expect(t.clock.now - start == .seconds(5))
    #expect(w.box.posts == [[w.box.to,w.box.body]])
    try await t.look("after")
    #expect(shown == 1 && w.box.posts.count == 1)
    await t.finish()
}
