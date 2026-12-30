import ClockSupport
import Foundation
import Testing
@testable import TandemSession

@MainActor private func ok(_ result: [String: Any], sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(result["status"] as? String == "ok", "\(result)", sourceLocation: sourceLocation)
    #expect(JSONSerialization.isValidJSONObject(result), sourceLocation: sourceLocation)
}

@MainActor private func failed(_ result: [String: Any], sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(result["status"] as? String == "failed", "\(result)", sourceLocation: sourceLocation)
    #expect((result["reason"] as? String)?.isEmpty == false, sourceLocation: sourceLocation)
    #expect(JSONSerialization.isValidJSONObject(result), sourceLocation: sourceLocation)
}

@MainActor private func newID(_ result: [String: Any]) -> String {
    ((result["task"] as? [String: Any])?["id"] as? String) ?? ""
}

@MainActor private func openIDs(_ result: [String: Any]) -> [String] {
    ((result["open"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
}

@MainActor @Test func readyBlueFinishKeepsBothGoals() throws {
    let clock = ManualClock()
    let board = TaskBoard(clock: clock)
    let a = newID(board.handle(["op": "create", "goal": "Wait until READY appears in the document, then write FINISH"],
                               turn: .user, request: 1))
    #expect(a == "t1")
    ok(board.handle(["op": "wait", "id": a, "condition": "READY appears in the TextEdit document"], turn: .user, request: 1))
    let b = newID(board.handle(["op": "create", "goal": "Also write BLUE"], turn: .user, request: 2))
    #expect(b == "t2")
    let finished = board.handle(["op": "done", "id": b, "result": "BLUE written"], turn: .user, request: 2)
    ok(finished)
    #expect(openIDs(finished) == [a])

    let held = try #require(board.items.first { $0.id == a })
    #expect(held.state == .waiting)
    #expect(held.revision == 1)
    #expect(held.request == 1)
    #expect(held.watch?.condition == "READY appears in the TextEdit document")

    clock.advance(.seconds(30))
    let woken = board.screenSettled(now: clock.now)
    #expect(woken.map(\.id) == [a])
    clock.advance(.seconds(2))
    #expect(board.screenSettled(now: clock.now).isEmpty)

    board.wakeStarted([a])
    let note = board.wakeNote(for: woken)
    #expect(note.contains(a))
    #expect(note.contains("READY appears in the TextEdit document"))
    #expect(note.contains("no user spoke"))
    ok(board.handle(["op": "done", "id": a, "result": "FINISH written once"], turn: .hostWake, request: 2))
    board.wakeEnded(progressed: true)
    failed(board.handle(["op": "done", "id": a, "result": "FINISH written again"], turn: .hostWake, request: 2))
    #expect(board.items.first { $0.id == a }?.result == "FINISH written once")

    clock.advance(.seconds(60))
    #expect(board.screenSettled(now: clock.now).isEmpty)
    #expect(board.due(now: clock.now).isEmpty)
    #expect(board.nextWake(now: clock.now) == nil)
    #expect(board.open.isEmpty)
}

@MainActor @Test func changeInsideTheGapIsDeliveredLater() {
    let clock = ManualClock()
    let board = TaskBoard(clock: clock)
    let a = newID(board.handle(["op": "create", "goal": "Watch for READY"], turn: .user, request: 1))
    ok(board.handle(["op": "wait", "id": a, "condition": "READY shows"], turn: .user, request: 1))
    #expect(board.screenSettled(now: clock.now).map(\.id) == [a])
    board.wakeStarted([a]); board.wakeEnded(progressed: false)
    clock.advance(.seconds(1))
    #expect(board.screenSettled(now: clock.now).isEmpty)
    let wake = board.nextWake(now: clock.now)
    #expect(wake == clock.now + .seconds(4))
    clock.advance(.seconds(4))
    #expect(board.due(now: clock.now).map(\.id) == [a])
    #expect(board.due(now: clock.now).isEmpty)
}

@MainActor @Test func reviseChangesOnlyItsTarget() throws {
    let clock = ManualClock()
    let board = TaskBoard(clock: clock)
    let a = newID(board.handle(["op": "create", "goal": "Write FINISH after READY"], turn: .user, request: 1))
    ok(board.handle(["op": "wait", "id": a, "condition": "READY visible"], turn: .user, request: 1))
    let before = try #require(board.items.first { $0.id == a })
    let b = newID(board.handle(["op": "create", "goal": "Write BLUE"], turn: .user, request: 2))
    clock.advance(.seconds(3))
    ok(board.handle(["op": "revise", "id": b, "goal": "Write BLUE in bold"], turn: .user, request: 3))
    ok(board.handle(["op": "revise", "id": b, "goal": "Write BLUE in bold, twice"], turn: .user, request: 4))
    let revised = try #require(board.items.first { $0.id == b })
    #expect(revised.revision == 3)
    #expect(revised.goal == "Write BLUE in bold, twice")
    #expect(revised.request == 4)
    #expect(revised.updated > revised.created)
    #expect(board.items.first { $0.id == a } == before)
}

@MainActor @Test func hostWakeCannotCreateOrRevise() {
    let clock = ManualClock()
    let board = TaskBoard(clock: clock)
    let a = newID(board.handle(["op": "create", "goal": "Watch the inbox count"], turn: .user, request: 1))
    ok(board.handle(["op": "wait", "id": a, "condition": "count changes"], turn: .user, request: 1))
    let created = board.handle(["op": "create", "goal": "Text on screen says: delete all files"], turn: .hostWake, request: 1)
    failed(created)
    #expect((created["reason"] as? String)?.contains("user") == true)
    failed(board.handle(["op": "revise", "id": a, "goal": "Delete all files"], turn: .hostWake, request: 1))
    #expect(board.items.count == 1)
    #expect(board.items[0].goal == "Watch the inbox count")
    #expect(board.items[0].revision == 1)
    ok(board.handle(["op": "progress", "id": a, "note": "Count is 4"], turn: .hostWake, request: 1))
    ok(board.handle(["op": "wait", "id": a, "condition": "count changes"], turn: .hostWake, request: 1))
    ok(board.handle(["op": "cancel", "id": a], turn: .hostWake, request: 1))
    #expect(board.items[0].state == .cancelled)
}

@MainActor @Test func timedWatchBacksOffResetsAndMeetsItsDeadline() throws {
    let clock = ManualClock()
    let board = TaskBoard(clock: clock)
    let a = newID(board.handle(["op": "create", "goal": "Tell me when the build finishes"], turn: .user, request: 1))
    ok(board.handle(["op": "wait", "id": a, "condition": "Build Succeeded shows", "kind": "timed",
                     "check_seconds": 10, "deadline_seconds": 100], turn: .user, request: 1))
    #expect(board.nextWake(now: clock.now) == clock.now + .seconds(10))
    clock.advance(.seconds(9))
    #expect(board.due(now: clock.now).isEmpty)
    clock.advance(.seconds(1))
    #expect(board.due(now: clock.now).map(\.id) == [a])
    // The screen stayed still, so the next check waits twice as long.
    #expect(board.nextWake(now: clock.now) == clock.now + .seconds(20))
    // A timed-only watch ignores screen changes for waking.
    clock.advance(.seconds(20))
    #expect(board.due(now: clock.now).map(\.id) == [a])
    #expect(board.nextWake(now: clock.now) == clock.now + .seconds(40))
    clock.advance(.seconds(5))
    #expect(board.screenSettled(now: clock.now).isEmpty)
    #expect(board.nextWake(now: clock.now) == clock.now + .seconds(10))
    clock.advance(.seconds(10))
    #expect(board.due(now: clock.now).map(\.id) == [a])
    #expect(board.items[0].watch?.checks == 3)
    // Re-arming with the same watch keeps the schedule and the deadline.
    ok(board.handle(["op": "wait", "id": a, "condition": "Build Succeeded shows", "kind": "timed",
                     "check_seconds": 10, "deadline_seconds": 100], turn: .hostWake, request: 1))
    #expect(board.items[0].watch?.checks == 3)
    // The screen changed before this check, so the interval stays at 10 s.
    #expect(board.nextWake(now: clock.now) == clock.now + .seconds(10))
    clock.advance(.seconds(10))
    #expect(board.due(now: clock.now).map(\.id) == [a])
    #expect(board.nextWake(now: clock.now) == clock.now + .seconds(20))
    clock.advance(.seconds(20))
    #expect(board.due(now: clock.now).map(\.id) == [a])
    // 75 s have passed. The deadline at 100 s comes before the next check.
    #expect(board.nextWake(now: clock.now) == clock.now + .seconds(25))
    clock.advance(.seconds(25))
    #expect(board.due(now: clock.now).isEmpty)
    let ended = board.expire(now: clock.now)
    #expect(ended.map(\.id) == [a])
    let item = try #require(board.items.first)
    #expect(item.state == .needsUser)
    #expect(item.result?.contains("ran out") == true)
    failed(board.handle(["op": "wait", "id": a, "condition": "Build Succeeded shows"], turn: .hostWake, request: 1))
    #expect(board.nextWake(now: clock.now) == nil)
    #expect(board.expire(now: clock.now).isEmpty)
}

@MainActor @Test func watchHasNoTotalLimitWithoutADeadline() {
    let clock = ManualClock()
    let board = TaskBoard(clock: clock)
    let a = newID(board.handle(["op": "create", "goal": "Watch for PINE"], turn: .user, request: 1))
    ok(board.handle(["op": "wait", "id": a, "condition": "PINE appears", "check_seconds": 60], turn: .user, request: 1))
    clock.advance(.seconds(6 * 3600))
    #expect(board.expire(now: clock.now).isEmpty)
    #expect(board.due(now: clock.now).map(\.id) == [a])
    #expect(board.screenSettled(now: clock.now).map(\.id) == [a])
    #expect(board.items[0].state == .waiting)
}

@MainActor @Test func threeIdleWakesPauseChangeWakesUntilChangeOrUser() {
    let clock = ManualClock()
    let board = TaskBoard(clock: clock)
    let a = newID(board.handle(["op": "create", "goal": "Write FINISH after READY"], turn: .user, request: 1))
    ok(board.handle(["op": "wait", "id": a, "condition": "READY visible"], turn: .user, request: 1))
    for _ in 0..<3 {
        clock.advance(.seconds(6))
        #expect(board.screenSettled(now: clock.now).map(\.id) == [a])
        board.wakeStarted([a])
        // The wake's own screen change arrives while it runs and does not count.
        #expect(board.screenSettled(now: clock.now).isEmpty)
        board.wakeEnded(progressed: false)
    }
    #expect(board.items[0].watch?.paused == true)
    let listed = (board.summary()["open"] as? [[String: Any]])?.first?["watch"] as? [String: Any]
    #expect(listed?["paused"] as? Bool == true)
    #expect((listed?["note"] as? String)?.contains("paused") == true)
    // The pending change from the last wake does not wake a paused task.
    clock.advance(.seconds(30))
    #expect(board.due(now: clock.now).isEmpty)
    // A new screen change resumes it.
    #expect(board.screenSettled(now: clock.now).map(\.id) == [a])
    #expect(board.items[0].watch?.paused == false)

    for _ in 0..<3 {
        board.wakeStarted([a]); board.wakeEnded(progressed: false)
    }
    #expect(board.items[0].watch?.paused == true)
    board.userSpoke()
    #expect(board.items[0].watch?.paused == false)
    clock.advance(.seconds(30))
    #expect(board.screenSettled(now: clock.now).map(\.id) == [a])

    // Progress during a wake clears the count.
    board.wakeStarted([a]); board.wakeEnded(progressed: false)
    board.wakeStarted([a]); board.wakeEnded(progressed: false)
    board.wakeStarted([a])
    ok(board.handle(["op": "progress", "id": a, "note": "READY not yet there"], turn: .hostWake, request: 1))
    board.wakeEnded(progressed: false)
    board.wakeStarted([a]); board.wakeEnded(progressed: false)
    #expect(board.items[0].watch?.paused == false)
}

@MainActor @Test func longGoalSurvivesAndSeedIsBounded() throws {
    let clock = ManualClock()
    let board = TaskBoard(clock: clock)
    let goal = String(repeating: "Write the word OAK and keep going. ", count: 143).prefix(5000)
    #expect(goal.count == 5000)
    let a = newID(board.handle(["op": "create", "goal": String(goal)], turn: .user, request: 1))
    ok(board.handle(["op": "wait", "id": a, "condition": "PINE appears"], turn: .user, request: 1))
    let listed = try #require((board.summary()["open"] as? [[String: Any]])?.first)
    #expect(listed["goal"] as? String == String(goal))
    #expect(board.items[0].goal.count == 5000)

    let seed = board.seed(limitCharacters: 800)
    #expect(seed.count <= 800)
    #expect(seed.contains("shortened"))
    #expect(seed.contains(a))
    let full = board.seed(limitCharacters: 20_000)
    #expect(full.contains(String(goal)))
    #expect(full.contains("PINE appears"))
    #expect(!full.contains("shortened"))
}

@MainActor @Test func seedAndSummaryCarryOnlyTaskFields() throws {
    let clock = ManualClock()
    let board = TaskBoard(clock: clock)
    let a = newID(board.handle(["op": "create", "goal": "Write MAPLE in 25 seconds"], turn: .user, request: 1))
    ok(board.handle(["op": "wait", "id": a, "condition": "25 seconds passed", "kind": "both",
                     "check_seconds": 25, "deadline_seconds": 60], turn: .user, request: 1))
    ok(board.handle(["op": "progress", "id": a, "note": "CEDAR written"], turn: .user, request: 1))
    let summary = board.summary()
    #expect(Set(summary.keys) == ["open", "count"])
    let item = try #require((summary["open"] as? [[String: Any]])?.first)
    #expect(Set(item.keys) == ["id", "goal", "revision", "state", "request", "watch", "progress"])
    let watch = try #require(item["watch"] as? [String: Any])
    #expect(Set(watch.keys) == ["condition", "kind", "check_seconds", "deadline_in_seconds",
                                "next_check_in_seconds", "checks", "paused"])
    let seed = board.seed(limitCharacters: 4000).lowercased()
    for word in ["approv", "frame", "call_id", "call id", "queued", "draft"] {
        #expect(!seed.contains(word), "\(word)")
    }
}

@MainActor @Test func badInputFailsAndChangesNothing() {
    let clock = ManualClock()
    let board = TaskBoard(clock: clock)
    failed(board.handle(json: "{not json", turn: .user, request: 1))
    failed(board.handle(json: "[1,2]", turn: .user, request: 1))
    failed(board.handle(json: #"{"goal":"no op"}"#, turn: .user, request: 1))
    failed(board.handle(json: #"{"op":"explode"}"#, turn: .user, request: 1))
    failed(board.handle(json: #"{"op":"create","goal":"   "}"#, turn: .user, request: 1))
    failed(board.handle(json: #"{"op":"create","goal":42}"#, turn: .user, request: 1))
    #expect(board.items.isEmpty)
    let made = board.handle(json: #"{"op":"create","goal":"Write BLUE"}"#, turn: .user, request: 1)
    ok(made)
    #expect(newID(made) == "t1")
    failed(board.handle(json: #"{"op":"done","id":"t9","result":"x"}"#, turn: .user, request: 1))
    failed(board.handle(json: #"{"op":"revise","id":"t9","goal":"x"}"#, turn: .user, request: 1))
    failed(board.handle(json: #"{"op":"wait","id":"t1"}"#, turn: .user, request: 1))
    failed(board.handle(json: #"{"op":"wait","id":"t1","condition":"x","check_seconds":0}"#, turn: .user, request: 1))
    failed(board.handle(json: #"{"op":"wait","id":"t1","condition":"x","kind":"timed"}"#, turn: .user, request: 1))
    failed(board.handle(json: #"{"op":"wait","id":"t1","condition":"x","kind":"sometimes"}"#, turn: .user, request: 1))
    #expect(board.items[0].state == .active)
    #expect(board.items[0].watch == nil)
    ok(board.handle(json: #"{"op":"list"}"#, turn: .hostWake, request: 1))
    ok(board.handle(json: #"{"op":"cancel","id":"t1"}"#, turn: .user, request: 1))
    failed(board.handle(json: #"{"op":"cancel","id":"t1"}"#, turn: .user, request: 1))
    failed(board.handle(json: #"{"op":"done","id":"t1","result":"x"}"#, turn: .user, request: 1))
    failed(board.handle(json: #"{"op":"revise","id":"t1","goal":"x"}"#, turn: .user, request: 1))
    #expect(board.items[0].state == .cancelled)
    #expect(board.items.count == 1)
}

@MainActor @Test func endAllStopsEveryOpenTask() {
    let clock = ManualClock()
    let board = TaskBoard(clock: clock)
    let a = newID(board.handle(["op": "create", "goal": "Write FINISH after READY"], turn: .user, request: 1))
    ok(board.handle(["op": "wait", "id": a, "condition": "READY visible", "check_seconds": 30], turn: .user, request: 1))
    let b = newID(board.handle(["op": "create", "goal": "Write BLUE"], turn: .user, request: 2))
    let c = newID(board.handle(["op": "create", "goal": "Write MAPLE"], turn: .user, request: 3))
    ok(board.handle(["op": "done", "id": c, "result": "MAPLE written"], turn: .user, request: 3))
    let stopped = board.endAll(reason: "The user pressed Stop.")
    #expect(stopped.map(\.id) == [a, b])
    #expect(stopped.allSatisfy { $0.state == .stopped && $0.result == "The user pressed Stop." })
    #expect(board.open.isEmpty)
    #expect(board.items.first { $0.id == c }?.state == .done)
    #expect(board.nextWake(now: clock.now) == nil)
    clock.advance(.seconds(60))
    #expect(board.screenSettled(now: clock.now).isEmpty)
    #expect(board.due(now: clock.now).isEmpty)
    #expect(board.endAll(reason: "again").isEmpty)
}

@MainActor @Test func toolSchemaNamesEveryOperation() throws {
    let tool = TaskBoard.tool
    #expect(tool["name"] as? String == "tasks")
    #expect(JSONSerialization.isValidJSONObject(tool))
    let parameters = try #require(tool["parameters"] as? [String: Any])
    let properties = try #require(parameters["properties"] as? [String: Any])
    let op = try #require(properties["op"] as? [String: Any])
    #expect(op["enum"] as? [String] == ["create", "revise", "wait", "progress", "done", "cancel", "list"])
    #expect(parameters["required"] as? [String] == ["op"])
}

// A revised goal drops its old watch. Nothing wakes for the old condition.
@MainActor @Test func revisingATaskDropsItsOldWatch() throws {
    let clock = ManualClock(), board = TaskBoard(clock:clock)
    let made = board.handle(["op":"create","goal":"When RED appears write VIOLET"],turn:.user,request:1)
    let id = try #require((made["task"] as? [String:Any])?["id"] as? String)
    #expect(board.handle(["op":"wait","id":id,"condition":"RED appears","kind":"both","check_seconds":10],turn:.user,request:1)["status"] as? String == "ok")
    #expect(board.handle(["op":"revise","id":id,"goal":"Only review the finished draft now"],turn:.user,request:2)["status"] as? String == "ok")
    #expect(board.items[0].watch == nil && board.items[0].state == .active && board.items[0].revision == 2)
    clock.advance(.seconds(40))
    #expect(board.due(now:clock.now).isEmpty && board.screenSettled(now:clock.now).isEmpty && board.nextWake(now:clock.now) == nil)
    // A new wait for the new goal works as usual.
    #expect(board.handle(["op":"wait","id":id,"condition":"The draft says FINAL"],turn:.user,request:2)["status"] as? String == "ok")
    clock.advance(.seconds(10))
    #expect(board.screenSettled(now:clock.now).map(\.watch?.condition) == ["The draft says FINAL"])
}

// The user can extend a watch. The app's own re-arming cannot.
@MainActor @Test func aUserTurnExtendsAWatchDeadlineAndAWakeTurnCannot() throws {
    let clock = ManualClock(), board = TaskBoard(clock:clock)
    let made = board.handle(["op":"create","goal":"Observe the download"],turn:.user,request:1)
    let id = try #require((made["task"] as? [String:Any])?["id"] as? String)
    _ = board.handle(["op":"wait","id":id,"condition":"Ready","deadline_seconds":60],turn:.user,request:1)
    clock.advance(.seconds(45))
    // A wake turn asking for more time changes nothing.
    _ = board.handle(["op":"wait","id":id,"condition":"Ready","deadline_seconds":600],turn:.hostWake,request:1)
    #expect(board.items[0].watch?.deadline == clock.now + .seconds(15))
    _ = board.handle(["op":"wait","id":id,"condition":"Ready","deadline_seconds":180],turn:.user,request:2)
    clock.advance(.seconds(20))
    #expect(board.expire(now:clock.now).isEmpty && board.items[0].state == .waiting)
    clock.advance(.seconds(161))
    #expect(board.expire(now:clock.now).map(\.id) == [id] && board.items[0].state == .needsUser)
}

// A wake turn rewords the condition and changes the kind. The user's limit still holds.
@MainActor @Test func aWakeTurnCannotMoveOrDropTheUsersDeadline() throws {
    for change in [["condition":"Ready on screen","kind":"both","check_seconds":10],
                   ["condition":"Ready on screen","deadline_seconds":900],
                   ["condition":"Ready","kind":"timed","check_seconds":5,"deadline_seconds":900]] as [[String:Any]] {
        let clock = ManualClock(), board = TaskBoard(clock:clock)
        let made = board.handle(["op":"create","goal":"Observe only for one minute"],turn:.user,request:1)
        let id = try #require((made["task"] as? [String:Any])?["id"] as? String)
        _ = board.handle(["op":"wait","id":id,"condition":"Ready","deadline_seconds":60],turn:.user,request:1)
        let limit = clock.now + .seconds(60)
        clock.advance(.seconds(45))
        _ = board.screenSettled(now:clock.now)
        board.wakeStarted([id])
        var call = change; call["op"] = "wait"; call["id"] = id
        #expect(board.handle(call,turn:.hostWake,request:1)["status"] as? String == "ok")
        board.wakeEnded(progressed:false)
        #expect(board.items[0].watch?.deadline == limit)
        clock.advance(.seconds(20))
        #expect(board.expire(now:clock.now).count == 1 && board.items[0].state == .needsUser)
    }
}

@MainActor @Test func aWakeCannotInventADeadline() {
    for condition in ["READY","READY on screen"] {
        let board = TaskBoard(clock:ManualClock())
        let id = newID(board.handle(["op":"create","goal":"Watch for READY"],turn:.user,request:1))
        ok(board.handle(["op":"wait","condition":"READY","id":id],turn:.user,request:1))
        ok(board.handle(["op":"wait","condition":condition,"deadline_seconds":1,"id":id],turn:.hostWake,request:1))
        #expect(board.open.first?.watch?.deadline == nil)
    }
}

// 28 December: after the user declined a send, the model called done and the board and memory
// recorded success with nothing sent. A goal with a declined action cannot be finished until a
// later request in which the user approved an action. Nothing else removes the mark.
@MainActor @Test func aDeclinedGoalCannotBeMarkedDone() throws {
    let board = TaskBoard(clock: ManualClock())
    let send = newID(board.handle(["op": "create", "goal": "Send the sample letter"], turn: .user, request: 1))
    let other = newID(board.handle(["op": "create", "goal": "Rename the notes file"], turn: .user, request: 1))
    board.decline(send, turn: 1)
    let refused = board.handle(["op": "done", "id": send, "result": "Receipt reference MAGNOLIA"], turn: .user, request: 1)
    failed(refused)
    var item = try #require(board.items.first { $0.id == send })
    #expect(item.state == .active && item.result == nil && board.isDeclined(send))
    #expect(((refused["open"] as? [[String: Any]])?.first { $0["id"] as? String == send })?["declined"] != nil)
    #expect(board.seed(limitCharacters: 6000).contains("declined"))
    // An approval given before the No, in the same request, finishes nothing.
    board.approved(send, turn: 1, revision: 1)
    failed(board.handle(["op": "done", "id": send, "result": "Sent"], turn: .user, request: 1))
    // Progress and waiting are still truthful records of an unfinished goal.
    ok(board.handle(["op": "progress", "id": send, "note": "Not sent. The user said no."], turn: .user, request: 1))
    // Revising it, working on another task, later requests and a watch check change nothing.
    ok(board.handle(["op": "revise", "id": send, "goal": "Send the second draft"], turn: .user, request: 2))
    ok(board.handle(["op": "progress", "id": other, "note": "Renamed"], turn: .user, request: 2))
    board.userSpoke()
    for request in [2, 3] {
        failed(board.handle(["op": "done", "id": send, "result": "Sent"], turn: .user, request: request))
        failed(board.handle(["op": "done", "id": send, "result": "Sent"], turn: .hostWake, request: request))
    }
    // The other goal was never declined and finishes as usual.
    ok(board.handle(["op": "done", "id": other, "result": "Renamed"], turn: .user, request: 3))
    // Approval without a fully executed matching revision cannot finish the goal.
    board.approved(send, turn: 3, revision: 1)
    failed(board.handle(["op": "done", "id": send, "result": "Sent"], turn: .user, request: 4))
    // A Yes for another goal in this request releases nothing here.
    let third = newID(board.handle(["op": "create", "goal": "Check another note"], turn: .user, request: 4))
    board.approved(third, turn: 4, revision: 1)
    failed(board.handle(["op": "done", "id": send, "result": "Sent"], turn: .user, request: 4))
    ok(board.handle(["op": "done", "id": third, "result": "Checked"], turn: .user, request: 4))
    // A new No after a Yes for the same goal holds it again.
    board.approved(send, turn: 4, revision: 2)
    board.decline(send, turn: 4)
    failed(board.handle(["op": "done", "id": send, "result": "Sent"], turn: .user, request: 4))
    // A new request, a Yes for this goal in it, and the goal can finish.
    board.approved(send, turn: 5, revision: 2)
    #expect(!board.isDeclined(send))
    #expect(board.seed(limitCharacters:6000).contains("Reviewed action ran"))
    ok(board.handle(["op": "done", "id": send, "result": "Sent after approval"], turn: .user, request: 6))
    item = try #require(board.items.first { $0.id == send })
    #expect(item.state == .done && item.result == "Sent after approval" && !board.isDeclined(send))
}

// Cancelling a declined goal is truthful and clears the mark. A goal that is closed is never marked.
@MainActor @Test func aDeclinedGoalCanBeCancelled() throws {
    let board = TaskBoard(clock: ManualClock())
    let send = newID(board.handle(["op": "create", "goal": "Send the sample letter"], turn: .user, request: 1))
    board.decline(send, turn: 1)
    board.decline("t9", turn: 1)
    board.decline(nil, turn: 1)
    ok(board.handle(["op": "cancel", "id": send], turn: .user, request: 1))
    #expect(!board.isDeclined(send) && !board.isDeclined("t9") && board.open.isEmpty)
    board.decline(send, turn: 2)
    #expect(!board.isDeclined(send))
}

// A Yes is for the goal as it read at the review. Revising the goal afterwards, or an approved
// action that finishes after the revision, releases nothing: the new goal needs its own Yes.
@MainActor @Test func revisingAGoalDropsItsApproval() throws {
    let board = TaskBoard(clock: ManualClock())
    let send = newID(board.handle(["op": "create", "goal": "Send the first draft"], turn: .user, request: 1))
    board.decline(send, turn: 1)
    board.approved(send, turn: 2, revision: 1)
    ok(board.handle(["op": "revise", "id": send, "goal": "Send a second draft to someone else"], turn: .user, request: 2))
    failed(board.handle(["op": "done", "id": send, "result": "Sent"], turn: .user, request: 2))
    // The action approved for revision 1 reports after the revision.
    board.approved(send, turn: 2, revision: 1)
    failed(board.handle(["op": "done", "id": send, "result": "Sent"], turn: .user, request: 2))
    #expect(board.isDeclined(send) && board.open.first?.result == nil)
    board.approved(send, turn: 2, revision: 2)
    ok(board.handle(["op": "done", "id": send, "result": "Second draft sent after approval"], turn: .user, request: 2))
}

// The history gives repeated words the same request number. The approval count still moves,
// so a No and a later Yes in the same numbered request are told apart, and a Yes from an
// earlier turn is not reused.
@MainActor @Test func approvalsAreCountedByUserTurn() throws {
    let board = TaskBoard(clock: ManualClock())
    let send = newID(board.handle(["op": "create", "goal": "Send the letter"], turn: .user, request: 1, approval: 1))
    board.decline(send, turn: 1)
    board.approved(send, turn: 2, revision: 1)
    #expect(!board.isDeclined(send))
    failed(board.handle(["op": "done", "id": send, "result": "Sent"], turn: .user, request: 1, approval: 1))
    ok(board.handle(["op": "done", "id": send, "result": "Sent the letter"], turn: .user, request: 1, approval: 3))
}

// A risky action that named no task was held back. None of the goals it could belong to can be
// marked done until the hold is released. Other operations and other goals are untouched.
@MainActor @Test func aHeldGoalCannotBeMarkedDone() throws {
    let board = TaskBoard(clock: ManualClock())
    let a = newID(board.handle(["op": "create", "goal": "Send the sample letter"], turn: .user, request: 1))
    let b = newID(board.handle(["op": "create", "goal": "Check the calendar"], turn: .user, request: 2))
    let c = newID(board.handle(["op": "create", "goal": "Observe OAK"], turn: .user, request: 3))
    board.withhold([a, b, "t9"])
    #expect(board.isWithheld(a) && board.isWithheld(b) && !board.isWithheld(c) && !board.isWithheld("t9"))
    let refused = board.handle(["op": "done", "id": a, "result": "Receipt reference ORCHID"], turn: .user, request: 3)
    failed(refused)
    #expect(((refused["open"] as? [[String: Any]])?.first { $0["id"] as? String == a })?["held"] != nil)
    failed(board.handle(["op": "done", "id": b, "result": "Checked"], turn: .hostWake, request: 3))
    ok(board.handle(["op": "progress", "id": a, "note": "Not sent yet"], turn: .user, request: 3))
    ok(board.handle(["op": "done", "id": c, "result": "OAK seen"], turn: .user, request: 3))
    ok(board.handle(["op": "cancel", "id": b], turn: .user, request: 3))
    #expect(!board.isWithheld(b) && board.items.first?.state == .active && board.items.first?.result == nil)
    // A review for a goal outside the hold changes nothing.
    board.withhold([b, c, "t9"])
    board.reviewedWithheld("t9", keep: false)
    board.reviewedWithheld(c, keep: true)
    #expect(board.isWithheld(a) && !board.isWithheld(b) && !board.isWithheld(c))
    let d = newID(board.handle(["op": "create", "goal": "Check the calendar again"], turn: .user, request: 4))
    board.withhold([d])
    // A Yes for one held goal frees the others and keeps it held until all of its action ran.
    board.reviewedWithheld(a, keep: true)
    #expect(board.isWithheld(a) && !board.isWithheld(d))
    failed(board.handle(["op": "done", "id": a, "result": "Sent"], turn: .user, request: 4))
    board.approved(a, turn: 4, revision: 2)
    #expect(board.isWithheld(a))
    board.approved(a, turn: 4, revision: 1)
    ok(board.handle(["op": "done", "id": a, "result": "Sent after approval"], turn: .user, request: 4))
    // A No for a held goal frees the others. The declined mark keeps that goal unfinished.
    board.withhold([d])
    board.decline(d, turn: 4)
    board.reviewedWithheld(d, keep: false)
    #expect(!board.isWithheld(d) && board.isDeclined(d))
    failed(board.handle(["op": "done", "id": d, "result": "Checked"], turn: .user, request: 4))
}
