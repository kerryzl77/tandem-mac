import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// The transport reader can accept the next call while the executor still owns the first.
// Lose the connection in that interval, before any tool output is sent. Only the first
// call reached the scripted executor. Check the actual context sent to the new connection.
@MainActor @Test(arguments:[false,true], [false,true])
func reconnectKeepsEachExecutionWithItsOwnCall(overlap: Bool, protectedField: Bool) async throws {
    let t = Talk()
    try await t.start()
    let first = t.line
    first.legacyActions = false
    try await t.loop.submit("Fill in the two fields in order.")
    func emit(_ id: String, text: String) {
        let arguments = #"{"frame_id":"f_\#(first.frames)","effect":"none","commands":[{"do":"type","text":"\#(text)"}]}"#
        first.emit(["type":"response.output_item.done","response_id":id,"item":[
            "type":"function_call","name":"act","arguments":arguments,"call_id":id]])
    }
    t.dispatch = { [unowned t] act, approved in
        t.loop.guardEffect(act,approved:approved)
        // The Mac has an outcome, but its asynchronous execution callback is still pending.
        var result = protectedField
            ? BatchResult([.failed],note:InputFailure.protectedField.description)
            : BatchResult([.ok])
        result.posted_characters = protectedField ? 0 : 3
        do { try await t.until("transport revoked the running tool") { Task.isCancelled } }
        catch { Issue.record("Did not observe transport loss") }
        t.loop.effectFinished(result)
        return result
    }
    t.created("A")
    emit("A",text:"OAK")
    try await t.until("A dispatched") { first.executed.count == 1 }
    first.emit(["type":"response.completed","response":["id":"A"]])
    if overlap {
        // Backend parallel_tool_calls is false. The next response arrives separately.
        t.created("B")
        emit("B",text:"PINE")
    }
    first.emit(["type":"error","error":["message":LiveBrain.closedMessage]])
    try await t.until("transport gap") { t.log.count("connection_ended") == 1 }
    t.clock.advance(.seconds(1))
    try await t.until("replacement connection") { t.lines.count == 2 }
    t.line.emit(["type":"session.started"])
    try await t.until("replacement screenshot") { t.line.frames == 1 }
    let actions = t.line.messages.filter { $0.hasPrefix("Action: act ") }
    print("CALL REPLAY overlap=\(overlap) protected=\(protectedField) \(actions)")
    #expect(first.executed.map(\.commands) == [[.type("OAK")]])
    #expect(!first.sent.contains { ($0["item"] as? Object)?["type"] as? String == "function_call_output" })
    #expect(t.line.executed.isEmpty)
    await t.finish()
    try #require(actions.count == (overlap ? 2 : 1))
    #expect(actions[0].contains(protectedField ? "failed" : "succeeded"))
    #expect(actions[0].contains(protectedField ? "password field" : "OAK"))
    if protectedField { #expect(!actions.joined().contains("OAK")) }
    if overlap {
        #expect(actions[1].contains("PINE"))
        #expect(!actions[1].contains("succeeded") && !actions[1].contains("failed"))
        #expect(!actions[1].contains("Characters typed"))
    }
}
