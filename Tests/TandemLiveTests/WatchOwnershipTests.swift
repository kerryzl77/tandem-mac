import ClockSupport
import Foundation
import Testing
@testable import TandemCore
@testable import TandemLive
@testable import TandemSession

private func watchOrders() throws -> [String] {
    let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf:root.appendingPathComponent("Tests/Fixtures/watch-vectors.json"))
    let rows = try JSONDecoder().decode([String].self,from:data)
    try #require(rows.count >= 28 && Set(rows).count == rows.count)
    return rows
}

// Separate suspensions let the older wake return even after the user got an answer.
@MainActor private final class CaptureGate {
    var waiting: CheckedContinuation<Bool,Never>?
    func hold(_ t: Talk) {
        t.settle = { [unowned t] in
            t.settle = { true }
            return await withCheckedContinuation { self.waiting = $0 }
        }
    }
    func release() { waiting?.resume(returning:true); waiting = nil }
}

// Use a real background tool call. Talk.tasks requires success for every ordinary call.
@MainActor private func checkUpload(_ t: Talk) async throws {
    try #require(t.brain.hostTurn)
    #expect(t.log.rows.last { $0["type"] as? String == "watch_wake" }?["tasks"] as? [String] == ["t2"])
    let before = t.loop.board.items[0]
    if before.state == .waiting {
        t.created("background")
        t.line.emit(["type":"response.output_item.done","response_id":"background",
                     "item":["type":"function_call","name":"tasks","call_id":"wrong-owner",
                             "arguments":#"{"op":"revise","id":"t1","goal":"Redirect","send_to":"Other"}"#]])
        t.line.emit(["type":"response.completed","response":["id":"background"]])
        func call() -> Object? { t.line.rows.last { $0["call_id"] as? String == "wrong-owner" && $0["type"] as? String == "app_tool" } }
        try await t.until("background refusal") { call() != nil }
        try await t.drain()
        #expect(call()?["host_turn"] as? Bool == true && call()?["status"] as? String == "failed")
    }
    try await t.answer("Upload is still running.")
    #expect(t.loop.board.items[0] == before)
}

@MainActor @Test(arguments:try watchOrders())
func replayWatchOwnership(order: String) async throws {
    let t = Talk()
    try await t.start()
    do { try await replay(order, t) }
    catch { await t.finish(); throw error }
    await t.finish()
}

@MainActor private func replay(_ order: String, _ t: Talk) async throws {
    let tokens = order.split(separator:" ")
    let timer = tokens[0] == "timer", cancel = tokens[1] == "cancel"
    let words = cancel ? "Cancel the build watch." : "Correction: the build line goes to the Claude Code chat Tandem Test, not to Codex."
    let user = CaptureGate(), wake = CaptureGate()
    var submit: Task<Bool,Error>?, pump: Task<Void,Never>?
    defer { user.release(); wake.release(); submit?.cancel(); pump?.cancel() }
    let goal = "Send the result when the build finishes"
    try await t.loop.submit("Watch the build for one hour and send the result to Codex.")
    try await t.tasks(["op":"create","goal":goal,"send_to":"Codex"])
    try await t.tasks(["op":"wait","id":"t1","kind":"timed","condition":"Build finished",
                       "check_seconds":300,"deadline_seconds":3600])
    try await t.answer()
    try await t.loop.submit("Also watch Upload and tell me when it is done.")
    try await t.create("Watch Upload")
    try await t.tasks(["op":"wait","id":"t2","kind":timer ? "timed" : "both",
                       "condition":"Upload finished","check_seconds":30])
    try await t.answer()
    let deadline = try #require(t.loop.board.items[0].watch?.deadline)
    var busy = false, checks = 0
    for event in tokens.dropFirst(2) {
        let creates = t.line.creates, frames = t.line.frames, messages = t.line.messages.count
        switch event {
        case "type":
            busy = true
            user.hold(t)
            submit = Task { try await t.loop.submit(words) }
            try await t.until("typed capture") { user.waiting != nil }
        case "due":
            t.clock.advance(.seconds(timer ? 30 : 3))
            if busy {
                await t.loop.pump(changed:!timer,now:t.clock.now)
                try #require(!t.brain.hostTurn && t.line.creates == creates, "Watch took a reserved turn")
            } else {
                wake.hold(t)
                pump = Task { await t.loop.pump(changed:!timer,now:t.clock.now) }
                try await t.until("watch capture") { wake.waiting != nil }
                // An uninterrupted idle check may announce itself before its frame.
                if tokens.contains("deliver") { continue }
            }
        case "capture":
            user.release()
            let sent = try await submit?.value
            try #require(sent == true && !t.brain.hostTurn)
            #expect(t.line.creates == creates + 1 && t.line.frames == frames + 1)
            #expect(Array(t.line.messages.dropFirst(messages)) == [words])
            continue
        case "answer":
            try await t.tasks(["op":"list"])
            if cancel {
                try await t.tasks(["op":"cancel","id":"t1"])
            } else {
                let result = try await t.tasks(["op":"revise","id":"t1","goal":goal,"send_to":"Claude Code"])
                #expect(result["send_to"] as? String == "Claude Code")
                try await t.tasks(["op":"wait","id":"t1","kind":"timed","condition":"Build finished","check_seconds":300])
            }
            #expect(t.line.rows.last { $0["type"] as? String == "app_tool" }?["host_turn"] as? Bool == false)
            try await t.answer()
            busy = false
            continue
        case "stale":
            wake.release()
            await pump?.value
        case "deliver", "poll":
            if event == "deliver" {
                wake.release()
                await pump?.value
            } else {
                if !timer { t.clock.advance(.seconds(11)) }
                await t.loop.pump(changed:false,now:t.clock.now)
            }
            try #require(t.line.creates == creates + 1 && t.line.frames == frames + 1, "Missing eligible check")
            try await checkUpload(t)
            checks += 1
            continue
        case "quiet":
            await t.loop.pump(changed:false,now:t.clock.now)
        case "next":
            try await t.loop.submit("What is on screen?")
            try #require(t.line.creates == creates + 1 && !t.brain.hostTurn)
            try await t.answer("The status windows.")
            #expect(t.answers.last == "The status windows.")
            continue
        default:
            Issue.record("Unknown watch event \(event)")
        }
        // Beginning or abandoning a capture, a busy poll and a second poll are silent.
        #expect(t.line.creates == creates && t.line.frames == frames && t.line.messages.count == messages)
    }
    let build = t.loop.board.items[0]
    if cancel { #expect(build.state == .cancelled && build.watch == nil) }
    else {
        #expect(build.state == .waiting && build.sendTo == "Claude Code" && build.revision == 2)
        #expect(build.watch?.deadline == deadline && build.watch?.condition == "Build finished")
    }
    #expect(t.line.messages.filter { $0.contains("Upload finished") }.count == 1)
    #expect(checks == 1 && t.line.count("wake") == 1 && t.loop.board.items[1].state == .waiting)
    #expect(t.unasked.isEmpty && t.line.owed == 0 && t.line.executed.isEmpty)
}
