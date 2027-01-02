import Foundation
import Testing
@testable import TandemInput
@testable import TandemCore
@testable import TandemLive
@testable import TandemSession

// The owner said to send again after interrupting a countdown. Live proposed
// a repeat click with a recipient and no body, after a connection renewal.
// A correct retry needs a new review, exactly one press and no user rescue.
@MainActor @Test(arguments:[false,true], [false,true])
func ownerRequestsSameDraftAgain(renew:Bool, includeBody:Bool) async throws {
    let w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:"escape")
    try await w.propose()
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    try await w.turn("stop","Wait, don't send.")
    try await w.answer("Cancelled. Would you like to send again?")
    if renew {
        try await t.drop()
        t.line.legacyActions = false
    }
    try await w.turn("again","Send it again.")
    try await t.look("fresh")
    let frame = "f_\(t.line.frames)"
    w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:w.screen))
    var send:Object = ["kind":"repeat","authority":"ordinary","recipient":w.box.to]
    if includeBody { send["body"] = w.box.body }
    let packet:Object = ["frame_id":frame,"commands":[["do":"click","x":60,"y":30] as Object],"effect":"external","send":send]
    let start = t.clock.now
    try await t.plain("retry",arguments:String(decoding:JSONSerialization.data(withJSONObject:packet),as:UTF8.self))
    #expect(w.cards.count == 2 && t.clock.now - start == .seconds(5))
    #expect(w.box.posts == [["Robin","Hello"]])
    try await t.look("receipt")
    #expect(w.cards.count == 2 && w.box.posts.count == 1)
    // A further proposal of the same message is its own card, which says so. A stop posts nothing.
    w.stopEvery = true
    try await w.propose()
    #expect(w.cards.count == 3 && w.cards.last?.contains("already posted at") == true && w.box.posts.count == 1)
    await t.finish()
}
