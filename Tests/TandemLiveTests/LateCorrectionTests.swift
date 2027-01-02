import Foundation
import Testing
@testable import TandemLive
@testable import TandemSession

// Words said after a send ran, while its request was still open, come after it. A new connection is told them in
// that order, whether or not a response has answered them.
@MainActor @Test(arguments:["after the send, dropped at once","after the send, answered","after the send, told with a look","before the send"])
func aLaterCorrectionIsToldAfterTheSend(route: String) async throws {
    let t = Talk(), late = route != "before the send"
    try await t.start()
    t.allow = true
    try await t.say(late ? "Send Robin hello" : "Send Robin hello No, at three")
    t.delegate("ask"); try await t.drain()
    try await t.risky("send")
    try #require(t.line.executed.count == 1)
    if route == "after the send, told with a look" {
        // The response that follows the send is open. The result of its look takes the words to the model.
        t.created("next"); try await t.say(" No, at three")
        t.line.emit(["type":"response.output_item.done","response_id":"next","item":["type":"function_call","name":"look","arguments":"{}","call_id":"seen"]])
        t.line.emit(["type":"response.completed","response":["id":"next"]])
        try await t.until("the look") { t.line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == "seen" } }
        try await t.drain()
    } else if late { try await t.say(" No, at three") }
    if route != "after the send, dropped at once" { try await t.answer("Okay.") }
    let count = t.lines.count
    t.line.close()
    try await t.until("the loss") { t.log.count("connection_ended") == count }
    t.clock.advance(.seconds(count))
    try await t.until("the new connection") { t.lines.count == count + 1 }
    try await t.until("its seed") { t.seeds.count > count - 1 && t.seeds.last?.isEmpty == false }
    let seed = try #require(t.seeds.last)
    let send = try #require(seed.firstIndex { $0.hasPrefix("Action: act") },"\(seed)")
    // The latest request is printed at the end. Its place in the order is where the seed says it arrived.
    var words = try #require(seed.lastIndex { $0.contains("No, at three") },"\(seed)")
    if seed[words].hasPrefix("Latest request") { words = seed.firstIndex { $0.hasPrefix("(The latest request") } ?? words }
    #expect((words > send) == late,"\(seed)")
    t.loop.stop()
}
