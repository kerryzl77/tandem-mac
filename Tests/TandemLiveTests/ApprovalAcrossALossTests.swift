import Foundation
import Testing
@testable import TandemApp
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// The user clicks Yes and the line is cut during the press. The session waits for the press before it takes up the
// loss, so no new connection can come in between. After the press, movement is a takeover again.
@MainActor @Test(arguments:[false,true]) func movementAfterAnApprovedActIsATakeoverAgain(lost: Bool) async throws {
    let b = PolicyBench(), t = b.t
    try await b.start(); try await b.look()
    b.world.body = "Hello"
    var returned = false, early = 0
    let run = try #require(t.dispatch)
    t.dispatch = { act,approved in
        let result = await run(act,approved)
        guard approved else { return result }
        b.input(.mouseMove)                 // The hand that clicked Yes.
        if lost {
            b.losing = true                 // Tells the bench that this call gets no answer.
            t.line.close()
            for _ in 0..<20 { t.clock.advance(.milliseconds(500)); await shortWait() }
            early = t.log.count("connection_ended") + t.lines.count - 1
        }
        #expect(!t.loop.paused)
        returned = true
        return result
    }
    #expect(try await b.act([PolicyBench.click(.send)],effect:"payment") { b.app.bubble.answer(true) })
    try await t.until("the press to return") { returned }
    #expect(early == 0 && b.posts == 1)
    if lost { try await b.reconnected(1) } else { try await t.drain() }
    try #require(!t.loop.paused && b.app.busy,"\(b.why())")
    // While Tandem only listens, movement disturbs nothing. During the next action it takes over.
    var moved = false
    b.world.onText = { b.world.onText = nil; moved = true; b.input(.mouseMove) }
    try await b.act([["do":"type","text":"Hi"]])
    #expect(moved && t.loop.paused && b.posts == 1)
    await b.end()
}
