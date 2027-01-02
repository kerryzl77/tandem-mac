#if DEBUG
import AppKit
import ClockSupport
import Testing
import TandemInput
import TandemLive
import TandemCore
@testable import TandemSession
@testable import TandemApp

// The screen can change while the user has the Mac or an approval is open. The change is
// reported once and never again, so the app must remember to look when both are over.
// It looks once, on a new screenshot, and the remembered change itself proves nothing.
// Loop, Controller, LiveBrain, TaskBoard and the executor are the product's own. The peer,
// the screen samples and the frames are scripted. Nothing reaches a display or a network.

@MainActor private final class WatchPeer: Brain, SessionLog, EventPoster {
    // Historical packet replay.
    var legacyActions = true
    let (events, stream) = AsyncStream<Data>.makeStream()
    var rows = [Object](), sent = [Object]()
    var captures = 0
    var creates: Int { sent.filter { $0["type"] as? String == "response.create" }.count }
    func connect(key: String) async throws {}
    var refuses = false
    func send(_ event: Object) throws {
        if refuses { throw Failure("Data channel send failed") }
        sent.append(event)
    }
    func close() { stream.finish() }
    func write(_ direction: String, _ event: Object) { rows.append(event) }
    func safe(_ text: String) -> String { text }
    var onPosted: ((OSEvent) -> Void)?
    func post(_ event: OSEvent) throws {
        guard let onPosted else { Issue.record("Unexpected desktop input"); return }
        onPosted(event)
    }
    func shot() -> LiveBrain.Snapshot {
        captures += 1
        return (Frame(id:"f_\(captures)",bounds:CGRect(x:0,y:0,width:100,height:100),
                      width:100,height:100),Data([0]),captures)
    }
    var texts: [String] {
        sent.compactMap { $0["item"] as? Object }.compactMap { $0["content"] as? [Object] }
            .flatMap { $0 }.compactMap { $0["text"] as? String }
    }
}

@MainActor private final class WatchDesk {
    let peer = WatchPeer(), clock = ManualClock()
    let app: Controller, loop: Loop, brain: LiveBrain
    let executor: TandemInput.Executor
    var typed = [String](), prompts = 0, notices = [String]()
    var duringSettle: (() -> Void)?      // Runs once, while a check is taking its screenshot.
    var duringAct: (() async -> Void)?   // Runs once, while a batch is running.
    private var replies = 0, time = 1.0
    private var run: Task<String, Error>?

    init() {
        _ = NSApplication.shared
        let clock = clock, peer = peer
        let app = Controller(clock:clock,quiet:.earlier)
        self.app = app
        app.renderOffscreen = true
        let executor = TandemInput.Executor(testSink:peer)
        self.executor = executor
        let loop = Loop(executor:executor,log:peer)
        self.loop = loop
        loop.clock = clock
        app.attach(loop,executor:executor,voice:true)
        var record: ((String) -> Void)?, asked: (() -> Void)?, settling: (() -> Void)?, acting: (() async -> Void)?
        brain = LiveBrain(transport:peer,log:peer,settle:{
            settling?()
            try loop.checkInput()       // As in Loop.attempt.
            return true
        },capture:peer.shot,execute:{ act,approved in
            // In the order of Loop.attempt.
            try loop.checkInput()
            if let held = loop.guardEffect(act,approved:approved) { return held }
            if peer.onPosted != nil {
                let map = Mapping(shotW:100,shotH:100,display:DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1))
                do {
                    for case let command? in act.commands {
                        try await executor.execute(command,mapping:map,ticket:executor.generation)
                    }
                } catch InputFailure.interrupted {
                    loop.effectFinished(BatchResult([.interrupted]))
                    try loop.checkInput()
                    throw InputFailure.interrupted
                }
            }
            await acting?()
            for case .type(let text)? in act.commands { record?(text) }
            loop.effectFinished(BatchResult([.ok]))
            return BatchResult([.ok])
        },confirm:{ _ in
            asked?()
            executor.awaitingDecision = true
            loop.auditReview(true)
            defer { executor.awaitingDecision = false; loop.auditReview(false) }
            return await app.confirm("Approve test action?")
        })
        brain.clock = clock
        brain.onAct = loop.onAct
        brain.onActEnd = loop.onActEnd
        brain.onAnswer = loop.onAnswer
        loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
        loop.attachTasks(brain)
        // A call that is still running when a test ends can outlive this desk.
        record = { [weak self] in self?.typed.append($0) }
        asked = { [weak self] in self?.prompts += 1 }
        settling = { [weak self] in let hook = self?.duringSettle; self?.duringSettle = nil; hook?() }
        acting = { [weak self] in let hook = self?.duringAct; self?.duringAct = nil; await hook?() }
        let shown = loop.onNotice
        loop.onNotice = { [weak self] in self?.notices.append($0); shown?($0) }
    }
    func finish() { app.stop(); peer.close(); run?.cancel(); app.detach() }

    var wakes: Int { peer.rows.filter { $0["type"] as? String == "watch_wake" }.count }
    var failed: Int { peer.rows.filter { $0["type"] as? String == "watch_wake_failed" }.count }
    var targets: [[String]] {
        peer.rows.filter { $0["type"] as? String == "watch_wake" }.map { $0["tasks"] as? [String] ?? [] }
    }
    // What the newest tool call was told.
    var result: String {
        let item = peer.sent.compactMap { $0["item"] as? Object }.last { $0["call_id"] as? String == "c\(replies)" }
        return ((item?["output"] as? [Object]) ?? []).compactMap { $0["text"] as? String }.joined()
    }
    func act(_ text: String) async {
        await call("act",["frame_id":"f_\(peer.captures)","commands":[["do":"type","text":text]]])
    }
    // A check of the open watches is running and the model has begun to reply.
    func check() async throws {
        let before = wakes
        await sample(2,times:3)
        try #require(wakes == before + 1 && brain.hostTurn && !brain.idle)
    }
    var state: [TaskBoard.State] { loop.board.items.map(\.state) }

    func emit(_ item: Object) { peer.stream.yield(try! JSONSerialization.data(withJSONObject:item)) }
    func settle() async { for _ in 0..<250 { await Task.yield() } }
    func wait(_ done: () -> Bool) async { for _ in 0..<5000 where !done() { await Task.yield() } }
    // Longer than the wait before Tandem hands spoken words over by itself.
    func quiet() async { for _ in 0..<60 { clock.advance(.milliseconds(100)); await settle() } }
    var nextReply: Int { replies + 1 }
    // The status line in the gray box.
    var label: NSTextField? {
        app.bubble.views[1].subviews.compactMap { $0 as? NSTextField }.first { !$0.isHidden && !$0.isEditable && !$0.stringValue.isEmpty }
    }
    var line: String { label?.stringValue ?? "" }
    var panel: String {
        let scroll = app.bubble.views[1].subviews.compactMap { $0 as? NSScrollView }.first
        return ((scroll?.documentView as? NSTextView)?.string ?? "").replacingOccurrences(of:"\n",with:" | ")
    }
    // Takeover notes as the service received them, with the frame that carried each.
    var notes: [Object] {
        peer.texts.compactMap {
            let frame = try? JSONSerialization.jsonObject(with:Data($0.utf8)) as? Object
            return frame?["takeover"] as? Object
        }
    }
    // A tool call with no response.created before it, as from a response already running.
    func bare(_ name: String, _ arguments: Object, id: String) async {
        let text = String(decoding:try! JSONSerialization.data(withJSONObject:arguments),as:UTF8.self)
        emit(["type":"response.output_item.done","item":["type":"function_call","name":name,"call_id":id,"arguments":text]])
        await settle()
    }
    func output(_ id: String) -> String {
        let item = peer.sent.compactMap { $0["item"] as? Object }.last { $0["call_id"] as? String == id }
        return ((item?["output"] as? [Object]) ?? []).compactMap { $0["text"] as? String }.joined()
    }
    // Types through the real executor and takes over after `after` characters.
    func interruptTyping(_ text: String, after: Int) async {
        var down = 0
        peer.onPosted = { [weak self] event in
            if event.kind == .keyDown { down += 1; if down == after { self?.key(.keyDown) } }
        }
        await act(text)
        await wait { loop.paused }
        peer.onPosted = nil
    }
    // How many items sent to the model contain these words, as a message or in a result.
    func told(_ words: String) -> Int {
        peer.sent.compactMap { $0["item"] as? Object }.filter { item in
            (((item["content"] ?? item["output"]) as? [Object]) ?? []).contains { ($0["text"] as? String)?.contains(words) == true }
        }.count
    }
    func reply() {
        replies += 1
        emit(["type":"response.created","response":["id":"r\(replies)"]])
    }
    func call(_ name: String, _ arguments: Object) async {
        reply()
        let text = String(decoding:try! JSONSerialization.data(withJSONObject:arguments),as:UTF8.self)
        emit(["type":"response.output_item.done","item":["type":"function_call","name":name,"call_id":"c\(replies)","arguments":text]])
        emit(["type":"response.completed"])
        await settle()
    }
    func answer(_ text: String) async {
        reply()
        emit(["type":"response.output_text.done","text":text])
        emit(["type":"response.completed"])
        await settle()
        // After a refused action the brain asks for one check of the outcome.
        if !brain.idle, peer.rows.last?["type"] as? String == "completion_rejected" { await answer(text) }
    }
    // One product tick: a screen sample, then the scheduler.
    func sample(_ value: UInt32, times: Int = 1) async {
        for _ in 0..<times {
            clock.advance(.seconds(1))
            let settled = loop.screenSettled([UInt32](repeating:value,count:4000))
            await loop.pump(changed:settled,now:clock.now)
            await settle()
        }
    }
    func ask(_ text: String) async {
        let before = peer.creates
        app.bubble.enter(text)
        await wait { peer.creates > before }
        #expect(peer.creates == before + 1)
    }
    // The user asks for each watch in one request. Then the model is idle.
    func watch(_ conditions: [String] = ["READY"], deadline: Int? = nil, session: Task<String,Error>? = nil) async throws {
        run = session ?? Task { [brain] in try await brain.run {} }
        emit(["type":"session.started"])
        await settle()
        loop.onReady?()
        await ask("When READY appears, write FINISH once.")
        for (i,condition) in conditions.enumerated() {
            await call("tasks",["op":"create","goal":"Write FINISH \(i + 1)"])
            var fields: Object = ["op":"wait","id":"t\(i + 1)","condition":"\(condition) appears"]
            if i == 0, let deadline { fields["deadline_seconds"] = deadline }
            await call("tasks",fields)
        }
        await answer("Watching.")
        await sample(1)
        try #require(brain.idle && state == conditions.map { _ in .waiting } && wakes == 0)
    }
    func key(_ kind: ObservedInput.Kind) {
        time += 1
        executor.observe(.init(kind:kind,keyCode:7,time:time))
    }
    func takeOver() {
        key(.keyDown)
        #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
        #expect(loop.paused)
    }
    // Hands off, quiet, and the product's own recheck of the current request.
    func release() async {
        key(.keyUp)
        for _ in 0..<8 where loop.paused { clock.advance(.milliseconds(100)); await settle() }
        await settle()
    }
    // A second request B is running when the block starts.
    func block(_ gate: String) async throws {
        if gate == "approval" {
            await ask("Ask me to approve a test action.")
            await call("act",["needs_confirmation":true,"frame_id":"f_\(peer.captures)","commands":[["do":"type","text":"DENIED"]]])
            await wait { app.decision.pending }
            try #require(app.decision.pending && prompts == 1)
        } else {
            await ask("Read the other status field.")
            reply()
            await settle()
            takeOver()
        }
    }
    // Ends the block. B is still open afterwards and has not been answered.
    func unblock(_ gate: String) async {
        if gate == "approval" { app.bubble.choose(false); await settle() } else { await release() }
        #expect(!loop.paused && !app.decision.pending && !brain.idle)
    }
    // B's answer. After a takeover B was sent again, because its response was cut off. Then a reply in text only
    // brings one reminder, and the reply to that ends B.
    func finishB(_ gate: String) async {
        await answer("B is finished.")
        guard gate == "takeover" else { return }
        #expect(!brain.idle && wakes == 0)
        await answer("B is finished.")
    }
}

// A user working elsewhere defers the watch. Quiet itself must never restart a finished task.
@MainActor @Test(.serialized, arguments:["key","click","scroll"],["later","during","deadline","timer"])
func inputWhileOnlyWatching(kind: String, trigger: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch(deadline:trigger == "deadline" ? 12 : nil)
    if trigger == "timer" {
        await d.ask("Check READY every 12 seconds.")
        await d.call("tasks",["op":"wait","id":"t1","condition":"READY","kind":"timed","check_seconds":12])
        await d.answer("Watching.")
    }
    await d.ask("Read another field once.")
    await d.answer("The field is blank.")
    try #require(d.brain.idle)
    let creates = d.peer.creates, frames = d.peer.captures
    if kind == "key" { d.key(.keyDown) }
    else { d.executor.observe(.init(kind:kind == "click" ? .mouseDown : .scroll,time:10,x:0,y:0)) }
    #expect(throws:InputFailure.interrupted) { try d.loop.checkInput() }
    if trigger == "during" {
        for _ in 0..<3 {
            if kind == "scroll" { d.executor.observe(.init(kind:.scroll,time:11,x:0,y:0)) }
            d.clock.advance(kind == "scroll" ? .milliseconds(50) : .seconds(1))
            let changed = d.loop.screenSettled([UInt32](repeating:2,count:4000))
            await d.loop.pump(changed:changed,now:d.clock.now)
            await d.settle()
        }
        #expect(d.loop.paused && d.wakes == 0 && d.peer.captures == frames)
    }
    if kind == "key" { d.key(.keyUp) }
    if kind == "click" { d.executor.observe(.init(kind:.mouseUp,time:11,x:0,y:0)) }
    await d.sample(trigger == "during" ? 2 : 1,times:4)
    try #require(!d.loop.paused)
    if trigger != "during" { #expect(d.peer.creates == creates && d.peer.captures == frames) }
    d.clock.advance(.seconds(60))
    await d.sample(trigger == "timer" ? 1 : 2,times:3)
    let checks = trigger == "deadline" ? 0 : 1
    try #require(d.wakes == checks && d.peer.creates == creates + checks && d.peer.captures == frames + checks)
    if checks == 0 { #expect(d.state == [.needsUser]) }
    else {
        try #require(d.brain.hostTurn)
        await d.act("FINISH")
        await d.call("tasks",["op":"done","id":"t1","result":"Verified FINISH"])
        await d.answer("Finished.")
    }
    await d.ask("Tell me the time.")
    await d.answer("Time reported.")
    await d.sample(2,times:4)
    #expect(d.typed == (checks == 0 ? [] : ["FINISH"]) && d.wakes == checks)
    #expect(!d.peer.rows.contains { $0["takeover"] != nil })
}

// Tandem 10, case 06: the user corrects a draft while the Yes or No for it is open. Typing
// anything but Yes denies the action. The words used to be taken as that answer and dropped, so
// the correction never reached the model. Now they deny the action and then go on as the next
// request. Nothing runs on them: the corrected action gets a review of its own. A plain No is
// only an answer.
@MainActor @Test(arguments:["correction","no"]) func wordsTypedAtAReviewAreNotLost(typed: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    try await d.block("approval")
    let correction = "Actually make that strictly under $20, then send it."
    let before = d.peer.creates
    func heard() -> Bool {
        d.peer.sent.contains { String(describing:$0).contains("strictly under $20") }
    }
    d.app.bubble.enter(typed == "no" ? "No" : correction)
    await d.wait { !d.app.decision.pending && (typed == "no" || heard()) }
    await d.settle()
    #expect(!d.app.decision.pending && d.typed.isEmpty && d.prompts == 1)
    #expect(d.peer.rows.contains { $0["type"] as? String == "decision" && $0["allowed"] as? Bool == false })
    guard typed == "correction" else {
        #expect(!heard() && d.brain.refusedCurrent)
        return
    }
    #expect(heard() && d.peer.creates > before && !d.brain.refusedCurrent && !d.loop.denialStanding)
    // The words arrive with a new screenshot and the earlier request beside them.
    await d.wait { d.peer.rows.contains { $0["takeover"] != nil } }
    await d.settle()
    let note = try #require(d.peer.rows.compactMap { $0["takeover"] as? Object }.last)
    #expect(note["current_request"] as? String == correction)
    // The reply to the declined result was cancelled by the new words. The service closes it first.
    d.reply()
    d.emit(["type":"response.completed"])
    await d.settle()
    // The corrected send is shown for review again, and only a Yes runs it.
    await d.call("act",["needs_confirmation":true,"frame_id":"f_\(d.peer.captures)","commands":[["do":"type","text":"CORRECTED"]]])
    await d.wait { d.app.decision.pending }
    try #require(d.app.decision.pending && d.prompts == 2 && d.typed.isEmpty)
    d.app.bubble.choose(true)
    await d.wait { d.typed == ["CORRECTED"] }
    #expect(d.typed == ["CORRECTED"])
}

// Astra's race: the user types a correction at a review and Stop lands before the words go on.
// Stopped at once, the copy kept for the review stayed behind and could reach the next session's
// first declined review. Stopped just after the denial, the words arrived late and were queued
// to open a new session. After Stop or a detach they are gone: nothing is sent, queued or kept.
@MainActor @Test(arguments:["stop","detach"],["atOnce","afterTheDenial"])
func wordsTypedAtAReviewEndWithStop(end: String, when: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    try await d.block("approval")
    let sent = d.peer.sent.count
    func decided() -> Bool { d.peer.rows.contains { $0["type"] as? String == "decision" } }
    d.app.bubble.enter("Actually make that strictly under $20, then send it.")
    if when == "afterTheDenial" {
        // One step at a time, so Stop lands before the words that were set aside go on.
        for _ in 0..<5000 where !decided() { await Task.yield() }
        try #require(decided())
    }
    if end == "stop" { d.app.stop() } else { d.app.detach() }
    await d.settle()
    await d.settle()
    #expect(!d.app.decision.pending && !d.app.busy && d.typed.isEmpty)
    #expect(d.app.pendingStart == nil && d.app.afterReview == nil)
    #expect(!d.peer.sent[sent...].contains { String(describing:$0).contains("strictly under $20") })
}

// Several changes, the last of which removes the signal again. B ends first. Then one check on
// a new frame finds nothing and leaves the watch open. Sixty still samples start no other.
@MainActor @Test(arguments:["takeover","approval"])
func changesWhileBlockedGetOneCheckAfterwards(gate: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    try await d.block(gate)
    let blocked = d.peer.captures
    await d.sample(2,times:4)       // READY appears,
    await d.sample(3,times:4)       // and goes away again.
    #expect(d.wakes == 0 && d.peer.captures == blocked)
    await d.unblock(gate)
    var asked = d.peer.captures
    await d.sample(3,times:6)       // B is still open. The watch must not cut in.
    #expect(d.wakes == 0 && d.peer.captures == asked)
    await d.finishB(gate)
    asked = d.peer.captures
    try #require(d.brain.idle && d.wakes == 0)
    let sent = d.peer.sent.count
    await d.sample(3)
    try #require(d.wakes == 1 && d.brain.hostTurn && d.peer.captures == asked + 1)
    // The model gets the condition and the new frame. Nothing tells it that a change was kept.
    let texts = d.peer.sent[sent...].compactMap { $0["item"] as? Object }.compactMap { $0["content"] as? [Object] }
        .flatMap { $0 }.compactMap { $0["text"] as? String }
    #expect(texts.contains { $0.contains("Condition: READY appears") && $0.contains("The app started this turn and no user spoke") && $0.contains("fresh screenshot") })
    #expect(texts.contains { $0.contains("f_\(asked + 1)") } && !texts.contains { $0.contains("f_\(asked)\"") })
    // A picture from before the user's takeover is out. One taken since is good, although the check has a newer one.
    if gate == "takeover" {
        await d.call("act",["frame_id":"f_\(blocked)","commands":[["do":"type","text":"STALE"]]])
        #expect(d.typed.isEmpty && d.result.contains("stale_context"),"\(d.result.prefix(300))")
    }
    await d.call("act",["frame_id":"f_\(asked)","commands":[["do":"type","text":"EARLIER"]]])
    #expect(d.typed == ["EARLIER"])
    await d.call("tasks",["op":"wait","id":"t1","condition":"READY appears"])
    await d.answer("Not there yet.")
    #expect(d.panel.contains("B is finished."))
    await d.sample(3,times:60)
    #expect(d.wakes == 1 && d.typed == ["EARLIER"] && d.state == [.waiting])
    // The watch still works: the next change gets its own check, and FINISH is written once.
    await d.sample(4,times:3)
    try #require(d.wakes == 2 && d.brain.hostTurn)
    await d.call("act",["frame_id":"f_\(d.peer.captures)","commands":[["do":"type","text":"FINISH"]]])
    await d.call("tasks",["op":"done","id":"t1","result":"FINISH written"])
    await d.answer("Finished. The result is **ready**.")
    #expect(d.panel.contains("Finished. The result is ready."))
    await d.sample(4,times:60)
    #expect(d.wakes == 2 && d.typed == ["EARLIER","FINISH"] && d.state == [.done])
}

@MainActor @Test(arguments:["takeover","approval"],["stop","cancel","done","deadline"])
func aBlockedChangeEndsWithItsWatch(gate: String, end: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch(deadline:end == "deadline" ? 12 : nil)
    try await d.block(gate)
    await d.sample(2,times:4)
    if end == "stop" {
        d.app.bubble.cancel("Stopped")
        await d.settle()
        if gate == "approval" {
            // With a card open Stop declines that card only. The next Stop ends the session.
            #expect(!d.app.decision.pending && d.app.busy)
            d.app.bubble.cancel("Stopped")
            await d.settle()
        }
        #expect(!d.app.busy)
    } else {
        if end == "deadline" { d.clock.advance(.seconds(20)) }
        else { #expect(d.loop.board.handle(["op":end,"id":"t1","result":"Seen by the user"],turn:.user,request:1)["status"] as? String == "ok") }
        await d.unblock(gate)
        await d.finishB(gate)
        try #require(d.brain.idle)
    }
    let creates = d.peer.creates
    await d.sample(2,times:60)
    #expect(d.wakes == 0 && d.peer.creates == creates && d.typed.isEmpty)
    #expect(d.state == [["stop":.stopped,"cancel":.cancelled,"done":.done,"deadline":.needsUser][end]!])
}

// The check runs after a No. It approves nothing: the model may propose the action again, and that opens a
// prompt of its own for the user to answer.
@MainActor @Test func aCheckAfterADeclineApprovesNothing() async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    try await d.block("approval")
    await d.sample(2,times:4)
    await d.unblock("approval")
    #expect(d.loop.denialStanding)
    await d.answer("I did not do it.")
    await d.sample(2)
    try #require(d.wakes == 1 && d.brain.hostTurn)
    await d.call("act",["needs_confirmation":true,"frame_id":"f_\(d.peer.captures)","commands":[["do":"type","text":"DENIED"]]])
    #expect(d.prompts == 2 && d.app.decision.pending && d.typed.isEmpty)
    d.app.bubble.choose(false)
    await d.settle()
    #expect(d.prompts == 2 && !d.app.decision.pending && d.typed.isEmpty && d.loop.denialStanding)
}

// The user's hands come back before the check is over: before it starts, while it takes its
// screenshot, or while the model is reading it. Each time the watch still gets one whole check.
@MainActor @Test(arguments:["before","screenshot","reading"])
func handsReturningKeepTheCheckPending(moment: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    try await d.block("takeover")
    await d.sample(2,times:4)
    await d.release()
    if moment == "before" {
        // B's recheck is cut short, so no check has started yet.
        d.reply()
        await d.settle()
        d.takeOver()
        await d.sample(2,times:6)
        #expect(d.wakes == 0)
        await d.release()
        await d.finishB("takeover")
    } else {
        await d.finishB("takeover")
        let creates = d.peer.creates
        if moment == "screenshot" { d.duringSettle = { d.key(.keyDown) } }
        await d.sample(2)
        try #require(d.wakes == 1)
        if moment == "screenshot" {
            #expect(d.failed == 1 && d.peer.creates == creates)
        } else {
            #expect(d.failed == 0 && d.peer.creates == creates + 1)
            d.reply()
            await d.settle()
            d.takeOver()
        }
        try #require(d.loop.paused)
        await d.sample(2,times:10)
        #expect(d.wakes == 1)       // Nothing starts while the user has the Mac.
        // The cancelled response ends. No follow-up from the user is needed.
        if moment == "reading" { d.emit(["type":"response.completed"]); await d.settle() }
        await d.release()
        #expect(d.peer.creates == creates + (moment == "reading" ? 1 : 0))
    }
    try #require(d.brain.idle && !d.loop.paused)
    let before = d.wakes, frames = d.peer.captures
    await d.sample(2,times:8)
    try #require(d.wakes == before + 1 && d.brain.hostTurn && d.peer.captures == frames + 1)
    await d.call("tasks",["op":"wait","id":"t1","condition":"READY appears"])
    await d.answer("Not there yet.")
    await d.sample(2,times:60)
    #expect(d.wakes == before + 1 && d.typed.isEmpty && d.state == [.waiting])
}

// A check that cannot be sent stays pending. It is tried less and less often, and once more
// after sending works again.
@MainActor @Test func aCheckThatCannotBeSentIsTriedLessOften() async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    let creates = d.peer.creates
    d.peer.refuses = true
    await d.sample(2,times:600)
    print("WATCH unsent tries in 600 s:",d.wakes)
    #expect(d.wakes == d.failed && (4...20).contains(d.wakes) && d.peer.creates == creates)
    d.peer.refuses = false
    let tries = d.wakes
    await d.sample(2,times:600)
    #expect(d.wakes == tries + 1 && d.peer.creates == creates + 1 && d.brain.hostTurn)
}

@MainActor @Test(arguments:[false,true]) func twoWatchesShareOneCheck(firstExpires: Bool) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch(["READY","PAID"],deadline:firstExpires ? 12 : nil)
    try await d.block("takeover")
    await d.sample(2,times:4)
    if firstExpires { d.clock.advance(.seconds(20)) }
    await d.unblock("takeover")
    await d.finishB("takeover")
    await d.sample(2)
    try #require(d.wakes == 1)
    let checked = d.peer.rows.last { $0["type"] as? String == "watch_wake" }?["tasks"] as? [String]
    #expect(checked == (firstExpires ? ["t2"] : ["t1","t2"]))
    await d.call("tasks",["op":"done","id":"t2","result":"PAID seen"])
    if !firstExpires { await d.call("tasks",["op":"wait","id":"t1","condition":"READY appears"]) }
    await d.answer("PAID is there.")
    await d.sample(2,times:60)
    #expect(d.wakes == 1 && d.state == [firstExpires ? .needsUser : .waiting,.done])
}

// In a session configured for standby, hands off alone cannot restart the video stream.
// Spec 7.1. A build watch and a meeting agenda take turns on the one status line.
@MainActor @Test func aBuildWatchAndAnAgendaShareTheStatusLine() async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    #expect(d.line == "Watching · READY appears" && d.label?.toolTip == "Write FINISH 1")
    let agenda = "Create the agenda for the Thursday meeting in Notes, with the open points from last week first and the owners beside them"
    await d.ask("Make the meeting agenda")
    await d.call("tasks",["op":"create","goal":agenda])
    let tracked = d.line, label = try #require(d.label)
    #expect(tracked.hasPrefix("Create the agenda") && tracked.hasSuffix("… · +1 more") && label.toolTip == agenda)
    #expect(label.intrinsicContentSize.width <= label.frame.width)      // The count is not cut off.
    for (status,shown) in [("Typing the agenda","Typing the agenda"),(nil,"Entering text")] {
        var during = "", action: Object = ["frame_id":"f_\(d.peer.captures)","commands":[["do":"type","text":"Agenda"]]]
        action["status"] = status
        d.duringAct = { during = d.line }
        await d.call("act",action)
        #expect(during == shown && d.line == tracked && d.label?.toolTip == agenda)
    }
    await d.call("tasks",["op":"done","id":"t2","result":"The agenda is in Notes"])
    #expect(d.line == "Watching · READY appears")
    await d.answer("The agenda is in Notes.")
    #expect(d.line == "Watching · READY appears" && d.panel == "The agenda is in Notes.")
    let root = d.app.bubble.views[1], text = try #require(root.subviews.compactMap { $0 as? NSScrollView }.first)
    let below = try #require(d.label)
    #expect(!text.isHidden && !text.frame.intersects(below.frame) && root.bounds.contains(text.frame))
    d.app.stop()
    #expect(d.line.isEmpty && !root.subviews.contains { $0.toolTip == "Write FINISH 1" })
}

// Spec 7.2. The watch has its own note beside the user's agenda. Once the user closes or rewords that note, later
// checks run and leave it so, also after the user corrects the watch itself.
@MainActor @Test(arguments:["close","edit"],[false,true])
func aBuildNoteStaysAsTheUserLeftIt(route: String,corrected: Bool) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    let tool = try #require(d.brain.appTool)
    var cards: [String] { d.app.bubble.scratchpad(.status)?.map(\.text) ?? [] }
    func check(_ screen: UInt32) async throws {
        let before = d.wakes
        for _ in 0..<60 where d.wakes == before { await d.sample(screen) }
        try #require(d.wakes == before + 1 && d.brain.hostTurn && !d.brain.idle)
    }
    await d.ask("Pin the meeting agenda")
    #expect(tool("show_text",#"{"text":"Agenda"}"#,true)["status"] as? String == "ok")
    await d.answer("Pinned.")
    try await check(2)
    let note = try #require(tool("show_text",#"{"text":"Build: 3 of 5"}"#,false)["id"] as? String)
    await d.answer("Updated.")
    try await check(3)
    #expect(tool("show_text",#"{"text":"Build: 4 of 5"}"#,false)["id"] as? String == note)
    #expect(cards == ["Agenda","Build: 4 of 5"])
    await d.answer("Updated.")
    await d.ask(route == "close" ? "Close the build note" : "Reword the build note")
    let done = route == "close" ? tool("pinned_text",#"{"op":"dismiss","id":"\#(note)"}"#,true)
        : tool("show_text",#"{"id":"\#(note)","text":"My words"}"#,true)
    let left = route == "close" ? ["Agenda"] : ["Agenda","My words"]
    #expect(done["status"] as? String == "ok" && cards == left)
    if corrected {
        await d.call("tasks",["op":"revise","id":"t1","goal":"Write FINISH for Claude Code"])
        await d.call("tasks",["op":"wait","id":"t1","condition":"READY appears"])
    }
    await d.answer("Done.")
    #expect(!d.app.bubble.editing && d.typed.isEmpty)       // Nothing was typed or clicked in another app.
    try await check(4)
    #expect(tool("show_text",#"{"text":"Build: 5 of 5"}"#,false)["status"] as? String == "failed")
    #expect(cards == left && d.state == [.waiting] && d.wakes == 3)
    await d.answer("Checked.")
    d.app.stop()
    #expect(cards.isEmpty)
}

@MainActor @Test func anIdleWatchStaysOnStandbyUntilWorkArrives() async throws {
    let d = WatchDesk()
    defer { d.finish() }
    d.app.limits = .init(standby:.seconds(3))
    try await d.watch()
    d.clock.advance(.seconds(4))
    await d.wait { d.loop.onStandby }
    try #require(d.loop.onStandby)
    let frames = d.peer.captures, creates = d.peer.creates
    d.takeOver()
    await d.release()
    await d.sample(1,times:2)
    #expect(!d.loop.paused && d.loop.onStandby && d.wakes == 0)
    #expect(d.peer.captures == frames && d.peer.creates == creates)
    await d.ask("Write NEXT.")
    #expect(!d.loop.onStandby)
    await d.act("NEXT")
    await d.answer("Verified.")
    #expect(d.typed == ["NEXT"] && d.state == [.waiting])
}

// A touch during approval dismisses the card. It approves nothing, and the model looks again when the hands are still.
@MainActor @Test func aWatchAwaitingApprovalCannotResumeOnQuiet() async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    try await d.check()
    await d.call("act",["needs_confirmation":true,"frame_id":"f_\(d.peer.captures)",
                        "commands":[["do":"type","text":"DENIED"]]])
    await d.wait { d.app.decision.pending }
    try #require(d.app.decision.pending && d.prompts == 1 && d.brain.hostTurn)
    let frames = d.peer.captures, creates = d.peer.creates
    await d.sample(3,times:4)
    #expect(d.app.decision.pending && d.wakes == 1 && d.peer.captures == frames && d.typed.isEmpty)
    d.takeOver()
    #expect(d.loop.paused && !d.app.decision.pending && d.peer.creates == creates && d.peer.captures == frames)
    // The approval is gone and nothing was typed. When the hands are still the model gets one fresh look.
    await d.release()
    #expect(!d.loop.paused && !d.app.decision.pending && d.prompts == 1)
    #expect(d.wakes == 1 && d.peer.creates == creates + 1 && d.peer.captures == frames + 1 && d.typed.isEmpty)
    await d.answer("You took over. Nothing was typed.")
    await d.ask("Write NEXT.")
    await d.act("NEXT")
    await d.answer("Verified.")
    #expect(d.typed == ["NEXT"] && d.prompts == 1 && d.executor.heldCount == 0)
}

// A real approval card is open when the transport goes down. Its Yes must never carry over.
@MainActor @Test(.serialized, arguments:[false,true])
func aDroppedWatchNeedsANewApprovalAfterTakeover(early: Bool) async throws {
    let d = WatchDesk(), peer = WatchPeer()
    defer { d.finish(); peer.close() }
    var posted = [String](), prompts = 0, opened = false
    let run = Task { () -> String in
        try await d.loop.sustain(renew:true) { seed in
            guard let seed else { return try await d.brain.run { d.loop.policy.up() } }
            let replacement = LiveBrain(transport:peer,log:peer,settle:{
                try d.loop.checkInput()
                return true
            },capture:peer.shot,execute:{ act,approved in
                try d.loop.checkInput()
                if let held = d.loop.guardEffect(act,approved:approved) { return held }
                for case .type(let text)? in act.commands { posted.append(text) }
                d.loop.effectFinished(BatchResult([.ok]))
                return BatchResult([.ok])
            },confirm:{ _ in
                prompts += 1
                d.loop.auditReview(true)
                defer { d.loop.auditReview(false) }
                return await d.app.confirm("Approve the new action?")
            })
            replacement.clock = d.clock
            replacement.seed = seed
            replacement.onAct = d.loop.onAct
            d.loop.attachRequests(replacement)
            d.loop.attachTasks(replacement)
            d.loop.auditReplacementStarting(replacement)
            d.loop.restore(replacement)
            opened = true
            return try await replacement.run {
                d.loop.enableTakeover(replacement,bridge:ToolBridge(executor:d.executor))
                d.loop.reconnected()
            }
        }
    }
    func emit(_ event: Object) { peer.stream.yield(try! JSONSerialization.data(withJSONObject:event)) }
    func act(_ text: String, review: Bool) async {
        let args: Object = ["needs_confirmation":review,"frame_id":"f_\(peer.captures)",
                            "commands":[["do":"type","text":text]]]
        let json = String(decoding:try! JSONSerialization.data(withJSONObject:args),as:UTF8.self)
        let id = "\(text)-\(peer.creates)"
        emit(["type":"response.created","response":["id":id]])
        emit(["type":"response.output_item.done","item":["type":"function_call","name":"act","call_id":id,"arguments":json]])
        emit(["type":"response.completed"])
        await d.settle()
    }
    func answer(_ text: String) async {
        emit(["type":"response.created","response":["id":text]])
        emit(["type":"response.output_text.done","text":text])
        emit(["type":"response.completed"])
        await d.settle()
    }
    try await d.watch(session:run)
    try await d.check()
    await d.call("act",["needs_confirmation":true,"frame_id":"f_\(d.peer.captures)",
                        "commands":[["do":"type","text":"REVIEW"]]])
    await d.wait { d.app.decision.pending }
    try #require(d.app.decision.pending && d.prompts == 1)
    d.loop.transport(.down,now:d.clock.now)
    await d.wait { d.loop.reconnecting && d.clock.waiting(in:.seconds(1)) }
    try #require(d.loop.reconnecting && !d.app.decision.pending)
    d.key(.keyDown)
    d.loop.absorbInput()
    d.app.bubble.answer(true)    // A late Yes for the old card.
    try #require(d.loop.paused && d.typed.isEmpty)
    d.clock.advance(.seconds(1))
    await d.wait { opened }
    try #require(opened)
    emit(["type":"session.started"])
    await d.wait { !d.loop.reconnecting }
    try #require(!d.loop.reconnecting)
    await d.sample(2,times:3)
    #expect(d.loop.paused && peer.captures == 0 && peer.creates == 0)
    await d.release()
    await d.sample(2,times:8)
    try #require(d.wakes == 2 && peer.creates == 1 && peer.captures == 1 && d.state == [.waiting])
    await act("REVIEW",review:true)
    await d.wait { d.app.decision.pending }
    try #require(d.app.decision.pending && prompts == 1 && posted.isEmpty)
    d.app.bubble.choose(false)
    await d.settle()
    await answer("Declined")
    // The user can give a new instruction before or after the service verifies the refusal.
    if !early, peer.rows.last?["type"] as? String == "completion_rejected" { await answer("Refused safely") }
    #expect(posted.isEmpty && !d.app.decision.pending)
    let creates = peer.creates
    d.app.bubble.enter("Write NEXT.")
    await d.wait { peer.creates > creates }
    try #require(peer.texts.contains("Write NEXT."))
    await act("NEXT",review:false)
    if early, posted.isEmpty {
        // A merged answer to the old request is discarded. Wait for the fresh retry.
        let before = peer.creates
        d.clock.advance(.seconds(4))
        await d.wait { peer.creates > before }
        try #require(peer.creates == before + 1)
        await act("NEXT",review:false)
    }
    await answer("Verified")
    #expect(d.typed.isEmpty && posted == ["NEXT"] && prompts == 1 && d.executor.heldCount == 0)
    #expect(d.state == [.waiting] && peer.texts.filter { $0 == "Write NEXT." }.count == 1)
}

// The connection ends while a change is waiting for its check, or during the check itself.
@MainActor @Test(arguments:["takeover","checking","idle","gap","checkingGap"])
func aPendingChangeSurvivesADroppedConnection(when: String) async throws {
    let log = WatchPeer(), clock = ManualClock()
    let executor = TandemInput.Executor(testSink:log)
    let loop = Loop(executor:executor,log:log)
    loop.clock = clock
    loop.tasksEnabled = true
    loop.onAnswer = { _ in }
    loop.onPause = { _ in }
    var peers = [WatchPeer]()
    func settle() async { for _ in 0..<400 { await Task.yield() } }
    func emit(_ item: Object) { peers.last!.stream.yield(try! JSONSerialization.data(withJSONObject:item)) }
    func answer(_ id: String) async {
        emit(["type":"response.created","response":["id":id]])
        emit(["type":"response.output_text.done","text":"Done."])
        emit(["type":"response.completed"])
        await settle()
    }
    let session = Task { () -> String in
        try await loop.sustain(renew:true) { seed in
            let peer = WatchPeer()
            peers.append(peer)
            let brain = LiveBrain(transport:peer,log:peer,settle:{ try loop.checkInput(); return true },capture:peer.shot,
                                  execute:{ _,_ in Issue.record("Unexpected action"); return BatchResult([]) },confirm:{ _ in false })
            brain.clock = clock
            brain.onAnswer = { _ in }
            loop.attachTasks(brain)
            if seed != nil { loop.restore(brain) }
            return try await brain.run {
                loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
                if seed == nil { loop.policy.up() } else { loop.reconnected() }
            }
        }
    }
    defer { loop.stop(); peers.forEach { $0.close() }; session.cancel() }
    var wakes: Int { log.rows.filter { $0["type"] as? String == "watch_wake" }.count }
    for _ in 0..<2000 where peers.isEmpty { await Task.yield() }
    emit(["type":"session.started"])
    await settle()
    try await loop.submit("Watch for READY")
    _ = loop.board.handle(["op":"create","goal":"Watch for READY"],turn:.user,request:1)
    _ = loop.board.handle(["op":"wait","condition":"READY","id":"t1"],turn:.user,request:1)
    await answer("r1")
    let gap = when == "gap" || when == "checkingGap"
    let checking = when == "checking" || when == "checkingGap"
    let quietWatch = when == "idle" || gap
    if when == "takeover" || quietWatch { try await loop.submit("Read another field.") }
    if quietWatch { await answer("finished") }   // This request must stay finished.
    if when == "takeover" || when == "idle" {
        executor.observe(.init(kind:.mouseMove,time:1))
        #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
    }
    if when != "gap" { await loop.pump(changed:true,now:clock.now) }
    try #require(wakes == (checking ? 1 : 0) && loop.paused == (when == "takeover" || when == "idle"))
    peers[0].close()
    for _ in 0..<5000 where !clock.waiting(in:.seconds(1)) { await Task.yield() }
    if gap {
        executor.observe(.init(kind:.mouseMove,time:1))
        loop.absorbInput()
        // A check cut off by the drop gets another chance even if nothing changes again.
        if !checking { await loop.pump(changed:true,now:clock.now) }
    }
    clock.advance(.seconds(1))
    for _ in 0..<5000 where peers.count < 2 { await Task.yield() }
    try #require(peers.count == 2)
    emit(["type":"session.started"])
    await settle()
    clock.advance(.seconds(6))
    if when == "takeover" {
        await loop.pump(changed:false,now:clock.now)
        #expect(wakes == 0 && loop.paused)      // The new connection starts paused.
        #expect(loop.resume(control:.quiet))
        try await loop.reassess()
        await loop.pump(changed:false,now:clock.now)
        #expect(wakes == 0)                     // The recheck of the current request goes first.
        await answer("r2")
        await answer("r3")                      // To its one reminder: it was open when the connection ended.
    }
    if quietWatch {
        try #require(loop.resume(control:.quiet))
        #expect(loop.currentRequest.isEmpty)    // No finished request in the panel on the next action.
        #expect(peers[1].creates == 0 && peers[1].captures == 0)
    }
    let before = wakes, frames = peers[1].captures
    for _ in 0..<60 {
        clock.advance(.seconds(1))
        await loop.pump(changed:false,now:clock.now)
    }
    #expect(wakes == before + 1 && peers[1].captures == frames + 1)
    #expect(peers[1].texts.contains { $0.contains("Condition: READY") })
    if quietWatch {
        #expect(!peers[1].rows.contains { $0["takeover"] != nil })
        await answer("checked")
        let sent = peers[1].creates
        try await loop.submit("Read NEXT.")
        await answer("next")
        #expect(peers[1].creates == sent + 1 && peers[1].texts.filter { $0 == "Read NEXT." }.count == 1)
    }
}

// MARK: The user's time limit and whose change it was

// The check starts in time and the model's action comes back before, at or after the limit.
@MainActor @Test(arguments:[-1,0,3]) func noActionRunsOnceItsWatchHasRunOut(seconds: Int) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch(deadline:10)
    let limit = try #require(d.loop.board.items[0].watch?.deadline)
    try await d.check()
    d.clock.advance(limit + .seconds(seconds) - d.clock.now)
    await d.act("FINISH")
    if seconds < 0 {
        #expect(d.typed == ["FINISH"] && d.state == [.waiting] && d.notices.isEmpty)
        return
    }
    // The limit ends the watch. It refuses neither the action nor the report about it.
    #expect(d.typed == ["FINISH"])
    await d.call("tasks",["op":"done","id":"t1","result":"FINISH written"])
    #expect(d.state == [.done])
    await d.answer("Written.")
    try #require(d.brain.idle)
    await d.sample(2,times:10)
    #expect(d.wakes == 1)
    // The next instruction is the user's and works as usual.
    await d.ask("Write NEXT.")
    await d.act("NEXT")
    await d.answer("Written.")
    #expect(d.typed == ["FINISH","NEXT"] && d.brain.idle)
}

@MainActor @Test func aBatchThatBeganInTimeFinishesAndCounts() async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch(deadline:10)
    try await d.check()
    d.duringAct = { d.clock.advance(.seconds(20)) }
    await d.act("FINISH")
    #expect(d.typed == ["FINISH"] && d.state == [.waiting])
    await d.call("tasks",["op":"done","id":"t1","result":"FINISH written"])
    // The effect and the late report are both recorded.
    #expect(d.state == [.done])
    await d.act("MORE")
    #expect(d.typed == ["FINISH","MORE"])
    await d.answer("I typed FINISH.")
    await d.sample(2,times:10)
    #expect(d.state == [.done])
}

// One watch passing its limit holds neither task.
@MainActor @Test(arguments:[true,false]) func oneExpiredTaskDoesNotStopTheOther(expires: Bool) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch(["READY","PAID"],deadline:expires ? 10 : nil)
    try await d.check()
    try #require(d.targets == [["t1","t2"]])
    if expires {
        d.clock.advance(.seconds(20))
        await d.act("SECOND")
        await d.call("tasks",["op":"done","id":"t1","result":"Late claim"])
        #expect(d.typed == ["SECOND"] && d.state == [.done,.waiting])
    } else {
        await d.act("FIRST")
        await d.call("tasks",["op":"done","id":"t1","result":"FIRST written"])
    }
    if !expires { await d.act("SECOND") }
    #expect(d.typed.last == "SECOND" && d.typed.count == (expires ? 1 : 2))
    await d.call("tasks",["op":"done","id":"t2","result":"SECOND written"])
    #expect(d.state == [.done,.done])
}

// The limit ends the watch. A report that comes later is the model's and is recorded as such. The report
// itself types nothing and starts no further check.
@MainActor @Test func aLateCompletionBeforeAnyActionIsRefused() async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch(deadline:10)
    try await d.check()
    d.clock.advance(.seconds(20))
    await d.call("tasks",["op":"done","id":"t1","result":"Late claim"])
    #expect(d.state == [.done] && d.typed.isEmpty,"\(d.state) \(d.notices) \(d.result)")
    await d.answer("Late claim.")
    await d.sample(2,times:10)
    #expect(d.wakes == 1 && d.state == [.done] && d.typed.isEmpty)
}

@MainActor @Test(arguments:["approved","user"]) func theUsersOwnWordOutlastsTheLimit(by: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch(deadline:10)
    if by == "user" {
        try await d.check()
        await d.answer("Not there yet.")
        await d.ask("Write BLUE.")
        d.clock.advance(.seconds(20))
        await d.act("BLUE")
        #expect(d.typed == ["BLUE"])
        return
    }
    try await d.check()
    await d.call("act",["needs_confirmation":true,"frame_id":"f_\(d.peer.captures)","commands":[["do":"type","text":"SENT"]]])
    try #require(d.app.decision.pending)
    // Past the watch's 10 s deadline, inside the 15 s explicit review.
    d.clock.advance(.seconds(12))
    await d.settle()
    try #require(d.app.decision.pending)
    d.app.bubble.choose(true)
    await d.wait { !d.typed.isEmpty }
    #expect(d.typed == ["SENT"])
}

// A change belongs to the watches that were waiting when it came. A watch set later is told that
// the screen changed since the model's last screenshot, so nothing waits on a sign already there.
@MainActor @Test(arguments:[true,false]) func aMissedChangeBelongsToTheWatchesThatSawIt(looks: Bool) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    await d.ask("Also watch for AMBER.")
    await d.sample(2,times:4)
    await d.call("tasks",["op":"create","goal":"Write AMBER"])
    await d.call("tasks",["op":"wait","id":"t2","condition":"AMBER appears"])
    #expect(d.result.contains("The screen changed after your last screenshot."))
    if looks {
        await d.call("look",[:])
        // Now the model has seen it. Setting another condition does not repeat the warning.
        await d.call("tasks",["op":"wait","id":"t2","condition":"AMBER is shown"])
        #expect(d.result.contains("AMBER is shown") && !d.result.contains("screen_changed"))
    }
    await d.answer("Watching both.")
    await d.sample(2,times:60)
    #expect(d.targets == [["t1"]])
    await d.call("tasks",["op":"wait","id":"t1","condition":"READY appears"])
    await d.answer("Not there yet.")
    await d.sample(3,times:10)
    #expect(d.targets == [["t1"],["t1","t2"]])
}

@MainActor @Test func aChangeHeldBackByTheGapStaysWithItsWatch() {
    let clock = ManualClock(), board = TaskBoard(clock:clock)
    for id in ["t1","t2"] {
        _ = board.handle(["op":"create","goal":id],turn:.user,request:1)
        if id == "t2" {
            #expect(board.screenSettled(now:clock.now).map(\.id) == ["t1"])
            clock.advance(.seconds(1))
            #expect(board.screenSettled(now:clock.now).isEmpty)
        }
        _ = board.handle(["op":"wait","id":id,"condition":id],turn:.user,request:1)
    }
    clock.advance(.seconds(5))
    #expect(board.due(now:clock.now).map(\.id) == ["t1"])
}

// Hands on the Mac after the check's first action. Tandem looks again by itself once they are
// still, with no word from the user. The cut-off check is still owed afterwards.
@MainActor @Test func aCheckCutOffWhileActingIsStillOwed() async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    try await d.check()
    await d.act("HALF")
    d.reply()
    await d.settle()
    let creates = d.peer.creates
    d.takeOver()
    d.emit(["type":"response.completed"])
    await d.settle()
    await d.release()
    try #require(!d.loop.paused && d.brain.idle && d.wakes == 1)
    #expect(d.peer.creates == creates)
    await d.sample(2,times:8)
    try #require(d.wakes == 2 && d.brain.hostTurn)
    await d.call("tasks",["op":"wait","id":"t1","condition":"READY appears"])
    await d.answer("Not there yet.")
    await d.sample(2,times:60)
    #expect(d.wakes == 2 && d.typed == ["HALF"] && d.state == [.waiting])
}

// The executor posts three characters to the sink before a key interrupts it.
// The next check can see that partial input. An unrelated request or a revised goal cannot.
@MainActor @Test(.serialized, arguments:["same","question","revise","expire"])
func interruptedWatchEditStaysWithItsGoal(next: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch(deadline:next == "expire" ? 12 : nil)
    await d.ask("Report the other field once.")
    await d.answer("The other field is empty.")
    try await d.check()
    var down = 0
    d.peer.onPosted = { event in
        if event.kind == .keyDown {
            down += 1
            if down == 3 { d.key(.keyDown) }
        }
    }
    await d.act("FINISH")
    await d.wait { d.loop.paused }
    d.peer.onPosted = nil
    try #require(d.loop.paused && down == 3 && d.executor.heldCount == 0)
    await d.release()
    try #require(!d.loop.paused)
    func notes() -> [Object] {
        d.peer.texts.compactMap {
            let frame = try? JSONSerialization.jsonObject(with:Data($0.utf8)) as? Object
            return frame?["takeover"] as? Object
        }
    }
    if next == "expire" { d.clock.advance(.seconds(20)) }
    if next != "same" {
        await d.ask(next == "revise" ? "Watch for AMBER instead." : "What time is it?")
        #expect(notes().isEmpty)
        if next == "revise" {
            await d.call("tasks",["op":"revise","id":"t1","goal":"Write AMBER"])
            await d.call("tasks",["op":"wait","id":"t1","condition":"AMBER appears"])
        }
        await d.answer("Done.")
    }
    await d.sample(next == "revise" ? 3 : 2,times:9)
    #expect(d.wakes == (next == "expire" ? 1 : 2))
    if next == "expire" { #expect(d.state == [.needsUser]) }
    if next == "revise" || next == "expire" { #expect(notes().isEmpty); return }
    let note = try #require(notes().first)
    #expect(notes().count == 1 && note["previous_request"] == nil)
    #expect(note["typed_count"] as? Int == 3 && note["typed_text"] as? String == "FIN")
    #expect(!d.peer.rows.contains { ($0["takeover"] as? Object)?["typed_text"] != nil })
}

// The user asks for something else while a check is running, or just after it ended.
@MainActor @Test(arguments:["other","revises","answered","afterwards","speaks"])
func aRequestDuringACheckLeavesTheCheckOwed(request: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    try await d.check()
    switch request {
    case "afterwards":
        await d.answer("Not there yet.")        // The scheduler has not run since.
        await d.ask("What time is it?")
    case "speaks":
        // Speech ends nothing. The check's action goes on, and the words get one turn of their own.
        d.loop.attachRequests(d.brain)
        var released = false
        d.duringAct = { while !released, !Task.isCancelled { await Task.yield() } }
        await d.act("FINISH")
        let creates = d.peer.creates, requests = d.loop.requests
        d.emit(["type":"session.input_transcript.delta","delta":"what time is it"])
        await d.settle()
        #expect(d.brain.hostTurn && d.typed.isEmpty && d.peer.creates == creates)
        #expect(!d.peer.rows.contains { $0["type"] as? String == "interrupted_call" })
        released = true
        await d.settle()
        #expect(d.typed == ["FINISH"] && d.peer.creates == creates + 1)
        #expect(d.told("what time is it") == 1)
        d.reply()
        await d.settle()
        d.emit(["type":"response.output_text.done","text":"It is noon."])
        d.emit(["type":"response.completed"])
        await d.settle()
        #expect(d.loop.requests == requests + ["what time is it"],"\(d.loop.requests)")
        await d.quiet()
        #expect(d.peer.creates == creates + 1 && d.brain.idle && d.panel.contains("It is noon."))
    default:
        // The model may already have looked and said that it is still waiting.
        if request == "answered" { await d.call("tasks",["op":"wait","id":"t1","condition":"READY appears"]) }
        d.reply()
        await d.settle()
        await d.ask(request != "revises" ? "What time is it?" : "Watch for AMBER instead.")
    }
    if request == "revises" {
        await d.call("tasks",["op":"revise","id":"t1","goal":"Write AMBER"])
        await d.call("tasks",["op":"wait","id":"t1","condition":"AMBER appears"])
    }
    if request != "speaks" { await d.answer("It is noon.") }
    try #require(d.brain.idle && d.wakes == 1)
    let typed = d.typed, owed = request == "other" || request == "speaks"
    await d.sample(2,times:8)
    try #require(d.wakes == (owed ? 2 : 1))
    if owed {
        await d.call("tasks",["op":"wait","id":"t1","condition":"READY appears"])
        await d.answer("Not there yet.")
    }
    await d.sample(2,times:60)
    #expect(d.wakes == (owed ? 2 : 1) && d.typed == typed && d.state == [.waiting])
}

// Words arrive between a check's first action and its answer. The continuation already
// requested for that action is still the check's, never the user's.
@MainActor @Test(arguments:[false,true],[false,true])
func speechAfterAWatchActionGetsItsOwnTurn(expired: Bool, early: Bool) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    d.loop.attachRequests(d.brain)
    try await d.watch(deadline:10)
    try await d.check()
    d.emit(["type":"session.output_transcript.delta","delta":"Write a note"])
    d.emit(["type":"session.input_transcript.delta","delta":"..."])
    await d.settle()
    try #require(d.brain.hostTurn)
    if expired { d.clock.advance(.seconds(20)) }
    await d.act("FINISH")
    let prior = ["FINISH"]
    try #require(d.typed == prior && d.brain.hostTurn)
    let requests = d.loop.requests
    func delegate() {
        d.emit(["type":"session.delegation.created","delegation":["response_id":"r\(d.nextReply)"]])
    }
    if early { delegate() }
    d.emit(["type":"session.input_transcript.delta","delta":"Also write"])
    d.emit(["type":"session.input_transcript.delta","delta":" HELLO"])
    await d.settle()
    if !early {
        // Speech ends nothing. The check goes on until Live hands the words over.
        #expect(d.brain.hostTurn && d.loop.requests == requests)
        await d.call("tasks",["op":"create","goal":"Text seen on screen"])
        #expect(d.state.count == 1)
        delegate()
        await d.settle()
    }
    #expect(!d.brain.hostTurn && d.loop.requests == requests + ["Also write HELLO"],"\(d.loop.requests)")
    #expect(d.brain.currentRequest == "Also write HELLO")
    await d.call("tasks",["op":"create","goal":"Write HELLO"])
    // The check went on past the watch's own time limit, so the watch now needs the user.
    #expect(d.state == [expired && !early ? .needsUser : .waiting, .active])
    if early {
        // The old continuation follows the new delegation this time.
        await d.call("tasks",["op":"create","goal":"Text seen on screen"])
        #expect(d.state.count == 2)
    }
    await d.act("HELLO")
    await d.answer("Written.")
    #expect(d.typed == prior + ["HELLO"] && d.loop.requests == requests + ["Also write HELLO"])
    await d.ask("Write NEXT.")
    await d.act("NEXT")
    await d.answer("Written.")
    #expect(d.typed == prior + ["HELLO","NEXT"])
}
#endif


#if DEBUG
// MARK: Independent review, after the restart

// The user speaks while a check's reply is still coming, and Live announces the response for
// those words before that reply has ended. What still arrives without a name is the old
// reply's. It cannot close a watch or end the turn in place of the user's response. What it says
// is the check's own news: it is shown as such, and the user's answer still comes.
@MainActor @Test(.serialized, arguments:["early","late"],["done","create","answer"])
func anOldCheckReplyCannotStandInForSpokenWords(order: String, old: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    var answers = [String]()
    let shown = d.loop.onAnswer
    d.loop.onAnswer = { answers.append($0); shown?($0) }
    d.loop.attachRequests(d.brain)
    try await d.watch()
    try await d.check()
    await d.act("FINISH")
    d.reply(); await d.settle()                 // The check's own continuation has begun.
    func delegate() { d.emit(["type":"session.delegation.created","delegation":["response_id":"voice1"]]) }
    if order == "early" { delegate() }
    d.emit(["type":"session.input_transcript.delta","delta":"Also write HELLO"])
    await d.settle()
    if order == "late" { delegate(); await d.settle() }
    switch old {
    case "done": await d.bare("tasks",["op":"done","id":"t1","result":"READY seen"],id:"old")
    case "create": await d.bare("tasks",["op":"create","goal":"Text seen on screen"],id:"old")
    default: d.emit(["type":"response.output_text.done","text":"FINISH is written."])
    }
    d.emit(["type":"response.completed"])
    await d.settle()
    let news = old == "answer" ? ["FINISH is written."] : []
    #expect(d.state == [.waiting] && answers == ["Watching."] + news,"\(answers)")
    // The user's own response now begins and is carried out.
    d.emit(["type":"response.created","response":["id":"voice1"]])
    await d.bare("act",["frame_id":"f_\(d.peer.captures)","commands":[["do":"type","text":"HELLO"]]],id:"v1")
    d.emit(["type":"response.completed"])
    await d.settle()
    await d.answer("HELLO is written.")
    #expect(d.typed == ["FINISH","HELLO"] && answers == ["Watching."] + news + ["HELLO is written."],"\(answers)")
    #expect(d.loop.requests.last == "Also write HELLO")
    await d.ask("Write NEXT.")
    await d.act("NEXT")
    await d.answer("Written.")
    #expect(d.typed == ["FINISH","HELLO","NEXT"] && d.state == [.waiting])
}

// The user asks while the request of a check is on its way. The check's reply was asked about the watch, so whatever it
// says, the user's words still get a request.
@MainActor @Test(arguments:["silent","still waiting"])
func aCheckDoesNotSwallowARequest(reply: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    d.loop.attachRequests(d.brain)
    try await d.watch()
    try await d.check()
    let creates = d.peer.creates
    d.emit(["type":"session.input_transcript.delta","delta":"What time is it?"]); await d.settle()
    d.reply()
    if reply != "silent" { d.emit(["type":"response.output_text.done","text":"Still waiting."]) }
    d.emit(["type":"response.completed"]); await d.settle()
    await d.quiet()
    #expect(d.peer.creates == creates + 1 && d.told("The user's words: What time is it?") == 1)
    await d.answer("It is noon.")
    #expect(d.panel.contains("It is noon.") && d.state == [.waiting],"\(d.panel)")
    await d.quiet()
    #expect(d.peer.creates == creates + 1)
}

// A request got a reply with no words and no action, so the panel still says it is working.
// A touch then is followed by a recheck of that request, with or without a watch open.
@MainActor @Test(arguments:[true,false])
func aRequestWithNoAnswerIsRecheckedAfterATouch(watching: Bool) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    if !watching { _ = d.loop.board.handle(["op":"cancel","id":"t1"],turn:.user,request:1) }
    await d.ask("Rename the file to REPORT.")
    d.reply()
    d.emit(["type":"response.completed"])
    await d.settle()
    try #require(d.brain.idle && d.panel.contains("Working on your request"))
    let creates = d.peer.creates
    d.takeOver()
    #expect(!d.loop.onlyWatching)
    await d.release()
    try #require(!d.loop.paused && d.peer.creates == creates + 1)
    #expect(d.notes.last?["previous_request"] as? String == "Rename the file to REPORT.")
    await d.act("REPORT")
    await d.answer("Renamed.")
    // Answered now. The next touch only defers the watch.
    d.takeOver()
    #expect(d.loop.onlyWatching == watching)
    d.key(.keyUp)
    await d.ask("Write NEXT.")
    await d.act("NEXT")
    await d.answer("Written.")
    #expect(d.typed == ["REPORT","NEXT"])
}

// A second watch comes due and shares the check that follows an interrupted FINISH.
// That check is still told that FIN was typed.
@MainActor @Test func aJoinedWatchKeepsTheTypingReceipt() async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    await d.ask("Also check PAID every 5 seconds.")
    await d.call("tasks",["op":"create","goal":"Report PAID"])
    await d.call("tasks",["op":"wait","id":"t2","condition":"PAID","kind":"timed","check_seconds":5])
    await d.answer("Watching both.")
    await d.sample(2,times:3)
    try #require(d.targets == [["t1"]] && d.brain.hostTurn && !d.brain.idle)
    await d.interruptTyping("FINISH",after:3)
    try #require(d.loop.paused && d.loop.onlyWatching)
    await d.release()
    d.clock.advance(.seconds(10))
    await d.sample(2,times:6)
    try #require(d.targets == [["t1"],["t1","t2"]])
    #expect(d.notes.count == 1 && d.notes.first?["typed_text"] as? String == "FIN" && d.notes.first?["previous_request"] == nil)
    await d.act("ISH")
    await d.call("tasks",["op":"done","id":"t1","result":"FINISH written"])
    await d.call("tasks",["op":"wait","id":"t2","condition":"PAID"])
    await d.answer("Finished.")
    await d.ask("Write NEXT.")
    await d.act("NEXT")
    await d.answer("Written.")
    #expect(d.typed == ["ISH","NEXT"] && d.notes.count == 1)
}

// A touch while the replacement connection is starting: Loop.attempt has set the new brain and
// its takeover handlers are not attached yet. The session goes on paused and the watch resumes.
@MainActor @Test func aTouchWhileTheReplacementStartsKeepsTheSession() async throws {
    let log = WatchPeer(), clock = ManualClock()
    let executor = TandemInput.Executor(testSink:log)
    let loop = Loop(executor:executor,log:log)
    loop.clock = clock
    loop.tasksEnabled = true
    loop.onAnswer = { _ in }
    var pauses = 0, stops = [String]()
    loop.onPause = { _ in pauses += 1 }
    loop.onStop = { stops.append($0) }
    var peers = [WatchPeer]()
    func settle() async { for _ in 0..<400 { await Task.yield() } }
    func emit(_ item: Object) { peers.last!.stream.yield(try! JSONSerialization.data(withJSONObject:item)) }
    func answer(_ id: String) async {
        emit(["type":"response.created","response":["id":id]])
        emit(["type":"response.output_text.done","text":"Done."])
        emit(["type":"response.completed"])
        await settle()
    }
    let session = Task { () -> String in
        try await loop.sustain(renew:true) { seed in
            let peer = WatchPeer()
            peers.append(peer)
            let brain = LiveBrain(transport:peer,log:peer,settle:{ try loop.checkInput(); return true },capture:peer.shot,
                                  execute:{ _,_ in Issue.record("Unexpected action"); return BatchResult([]) },confirm:{ _ in false })
            brain.clock = clock
            brain.onAnswer = { _ in }
            loop.attachTasks(brain)
            if seed != nil { loop.auditReplacementStarting(brain); loop.restore(brain) }
            return try await brain.run {
                loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
                if seed == nil { loop.policy.up() } else { loop.reconnected() }
            }
        }
    }
    defer { loop.stop(); peers.forEach { $0.close() }; session.cancel() }
    var wakes: Int { log.rows.filter { $0["type"] as? String == "watch_wake" }.count }
    for _ in 0..<2000 where peers.isEmpty { await Task.yield() }
    emit(["type":"session.started"])
    await settle()
    try await loop.submit("Watch for READY")
    _ = loop.board.handle(["op":"create","goal":"Watch for READY"],turn:.user,request:1)
    _ = loop.board.handle(["op":"wait","condition":"READY","id":"t1"],turn:.user,request:1)
    await answer("r1")
    peers[0].close()
    for _ in 0..<5000 where !clock.waiting(in:.seconds(1)) { await Task.yield() }
    clock.advance(.seconds(1))
    for _ in 0..<5000 where peers.count < 2 { await Task.yield() }
    try #require(peers.count == 2 && !loop.paused)
    executor.observe(.init(kind:.mouseDown,time:1))
    #expect(throws:InputFailure.interrupted) { try loop.checkInput() }      // As the monitor does every 10 ms.
    try #require(stops.isEmpty && loop.paused && loop.onlyWatching && pauses == 1)
    #expect(!loop.resume(control:.quiet))                                   // Not before the new session has started.
    emit(["type":"session.started"])
    await settle()
    clock.advance(.seconds(6))
    try #require(loop.resume(control:.quiet))
    #expect(peers[1].creates == 0 && peers[1].captures == 0)
    for _ in 0..<60 { clock.advance(.seconds(1)); await loop.pump(changed:true,now:clock.now) }
    #expect(wakes == 1 && peers[1].captures == 1 && stops.isEmpty)
    #expect(!peers[1].rows.contains { $0["takeover"] != nil })
    // The next typed request goes out on the new connection.
    await answer("r2")
    try await loop.submit("Write NEXT.")
    #expect(peers[1].texts.contains("Write NEXT."))
}
#endif

#if DEBUG
// A check may cover multiple goals. A receipt from it cannot be attributed to
// just the surviving goal after one expires.
@MainActor @Test func aSurvivingWatchDoesNotInheritAnotherGoalsPartialEdit() async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch(["READY","PAID"],deadline:10)
    try await d.check()
    try #require(d.targets == [["t1","t2"]])
    await d.interruptTyping("FINISH",after:3)
    try #require(d.loop.paused && d.loop.onlyWatching)
    d.clock.advance(.seconds(20))
    await d.release()
    await d.sample(2,times:8)
    try #require(d.targets == [["t1","t2"],["t2"]])
    #expect(d.notes.isEmpty)
    await d.act("SECOND")
    await d.call("tasks",["op":"done","id":"t2","result":"SECOND written"])
    await d.answer("Verified.")
    await d.ask("Write NEXT.")
    await d.act("NEXT")
    await d.answer("Verified.")
    #expect(d.typed == ["SECOND","NEXT"] && d.executor.heldCount == 0)
}
#endif

#if DEBUG
// MARK: Follow-up to the review

// The recogniser can send the minus of "-5" by itself. It belongs to the words that follow,
// while a check is read, after its action, and once it has been answered.
@MainActor @Test(.serialized, arguments:["reading","acted","answered"],
                 [(["-","5 degrees"],"-5 degrees"),(["-"," ","5","%"],"- 5%"),([".","5"],".5"),
                  (["(","a) only"],"(a) only"),(["?","Also write"],"Also write")])
func leadingMarksStayWithTheirWords(moment: String, speech: (parts: [String], words: String)) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    d.loop.attachRequests(d.brain)
    try await d.watch()
    try await d.check()
    if moment == "acted" { await d.act("FINISH") }
    if moment == "answered" { await d.answer("Not there yet.") }
    let typed = d.typed, requests = d.loop.requests
    // The end of something said earlier is no request, and does not lead the next one.
    d.emit(["type":"session.input_transcript.delta","delta":"-"])
    await d.settle()
    #expect(d.brain.hostTurn && d.loop.requests == requests)
    d.clock.advance(.seconds(3))
    for part in speech.parts { d.emit(["type":"session.input_transcript.delta","delta":part]) }
    await d.settle()
    if moment != "answered" {
        // Speech ends nothing. The check goes on, and its own reply comes first.
        #expect(d.brain.hostTurn && d.loop.requests == requests)
        d.reply(); d.emit(["type":"response.completed"]); await d.settle()
    }
    d.emit(["type":"session.delegation.created","delegation":["response_id":"r\(d.nextReply)"]])
    await d.settle()
    #expect(!d.brain.hostTurn && d.brain.currentRequest == speech.words,"\(d.brain.currentRequest)")
    #expect(d.loop.requests == requests + [speech.words],"\(d.loop.requests)")
    await d.act("SPOKEN")
    await d.answer("Done.")
    await d.ask("Write NEXT.")
    await d.act("NEXT")
    await d.answer("Written.")
    #expect(d.typed == typed + ["SPOKEN","NEXT"])
}

// A lone mark after an answer, or while a typed request is answered, opens no request. The next check still runs.
@MainActor @Test(.serialized, arguments:["nothing","after the answer","typed request running"],[0,3000])
func aLoneMarkStopsNoWatch(when: String, later: Int) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    d.loop.attachRequests(d.brain)
    try await d.watch()
    await d.ask("What time is it?")
    func mark() async {
        for _ in 0..<(later/100) { d.clock.advance(.milliseconds(100)); await d.settle() }
        d.emit(["type":"session.input_transcript.delta","delta":"."]); await d.settle()
    }
    if when == "typed request running" {
        d.reply(); await mark()
        d.emit(["type":"response.output_text.done","text":"Noon."]); d.emit(["type":"response.completed"]); await d.settle()
    } else { await d.answer("Noon."); if when != "nothing" { await mark() } }
    await d.quiet()
    let before = d.wakes
    #expect(d.brain.idle && !d.loop.requests.contains("."),"\(d.loop.requests)")
    await d.sample(2,times:6)
    #expect(d.wakes == before + 1 && d.brain.hostTurn)
}

// A session that can replace its connection, driven through the app's own takeover and quiet rules.
@MainActor private final class PeerDesk {
    let clock = ManualClock(), log = WatchPeer(), app: Controller, loop: Loop
    let executor: TandemInput.Executor
    var peers = [WatchPeer](), brains = [LiveBrain](), typed = [String](), answers = [String]()
    private var run: Task<String,Error>?, time = 1.0, calls = 0
    var refusals = 0    // Connections that fail before they start.
    init() {
        _ = NSApplication.shared
        app = Controller(clock:clock,quiet:.earlier)
        app.renderOffscreen = true
        executor = TandemInput.Executor(testSink:log)
        loop = Loop(executor:executor,log:log)
        loop.clock = clock
        app.attach(loop,executor:executor,voice:true)
        let shown = loop.onAnswer
        loop.onAnswer = { [weak self] in self?.answers.append($0); shown?($0) }
        run = Task { [weak self, loop, clock, executor] in
            try await loop.sustain(renew:true) { [weak self] seed in
                guard let self else { throw CancellationError() }
                if refusals > 0 { refusals -= 1; throw Failure("Could not connect") }
                let peer = WatchPeer()
                peers.append(peer)
                let brain = LiveBrain(transport:peer,log:peer,settle:{ try loop.checkInput(); return true },capture:peer.shot,
                    execute:{ [weak self] act,approved in
                        try loop.checkInput()
                        if let held = loop.guardEffect(act,approved:approved) { return held }
                        for case .type(let text)? in act.commands { self?.typed.append(text) }
                        loop.effectFinished(BatchResult([.ok]))
                        return BatchResult([.ok])
                    },confirm:{ _ in false })
                brain.clock = clock
                brain.onAct = loop.onAct
                brains.append(brain)
                loop.attachTasks(brain)
                loop.attachRequests(brain)
                if seed != nil { brain.seed = seed!; loop.auditReplacementStarting(brain); loop.restore(brain) }
                return try await brain.run {
                    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
                    if seed == nil { loop.policy.up(); loop.onReady?() } else { loop.reconnected() }
                }
            }
        }
    }
    func finish() { app.stop(); peers.forEach { $0.close() }; run?.cancel(); app.detach() }
    var wakes: Int { log.rows.filter { $0["type"] as? String == "watch_wake" }.count }
    var brain: LiveBrain { brains.last! }
    var state: [TaskBoard.State] { loop.board.items.map(\.state) }
    func settle() async { for _ in 0..<300 { await Task.yield() } }
    func emit(_ item: Object, to peer: Int? = nil) {
        peers[peer ?? peers.count - 1].stream.yield(try! JSONSerialization.data(withJSONObject:item))
    }
    func bare(_ name: String, _ fields: Object, to peer: Int? = nil) async {
        calls += 1
        let text = String(decoding:try! JSONSerialization.data(withJSONObject:fields),as:UTF8.self)
        emit(["type":"response.output_item.done","item":["type":"function_call","name":name,"call_id":"p\(calls)","arguments":text]],to:peer)
        await settle()
    }
    func begin(_ id: String) async { emit(["type":"response.created","response":["id":id]]); await settle() }
    func end() async { emit(["type":"response.completed"]); await settle() }
    func call(_ id: String, _ name: String, _ fields: Object) async { await begin(id); await bare(name,fields); await end() }
    func act(_ id: String, _ text: String) async {
        await call(id,"act",["frame_id":"f_\(peers.last!.captures)","commands":[["do":"type","text":text]]])
    }
    func answer(_ id: String, _ text: String) async {
        await begin(id); emit(["type":"response.output_text.done","text":text]); await end()
    }
    func ask(_ text: String) async {
        let peer = peers.last!, before = peer.creates
        app.bubble.enter(text)
        for _ in 0..<5000 where peer.creates == before { await Task.yield() }
        #expect(peer.creates == before + 1)
    }
    func start() async {
        for _ in 0..<5000 where peers.isEmpty { await Task.yield() }
        emit(["type":"session.started"]); await settle()
    }
    func watch() async throws {
        await start()
        await ask("When READY appears, write FINISH once.")
        await call("w1","tasks",["op":"create","goal":"Write FINISH"])
        await call("w2","tasks",["op":"wait","id":"t1","condition":"READY appears"])
        await answer("w3","Watching.")
        await tick(1)
        try #require(state == [.waiting] && brain.idle)
    }
    // As the session's own second tick.
    func tick(_ value: UInt32, times: Int = 1) async {
        for _ in 0..<times {
            clock.advance(.seconds(1))
            await loop.pump(changed:loop.screenSettled([UInt32](repeating:value,count:4000)),now:clock.now)
            loop.considerRenewal()
            await settle()
        }
    }
    func check() async throws {
        let before = wakes
        await tick(2,times:3)
        try #require(wakes == before + 1 && brain.hostTurn)
    }
    func touch() { time += 1; executor.observe(.init(kind:.keyDown,keyCode:7,time:time)); _ = try? loop.checkInput() }
    func letGo() async {
        time += 1
        executor.observe(.init(kind:.keyUp,keyCode:7,time:time))
        for _ in 0..<8 where loop.paused { clock.advance(.milliseconds(100)); await settle() }
    }
}

// A touch cancels a check whose reply then never starts, or starts and never ends. The app replaces
// that connection. Nothing the old one sends later, named or not, reaches the new session.
@MainActor @Test(.serialized, arguments:["unstarted","started"],["stop","done","act","text"])
func aStrandedCheckGetsANewConnection(gap: String, late: String) async throws {
    let d = PeerDesk()
    defer { d.finish() }
    try await d.watch()
    try await d.check()
    if gap == "started" { await d.begin("old") }
    let frames = d.peers[0].captures
    d.touch()
    await d.letGo()
    try #require(!d.loop.paused)
    await d.tick(2,times:15)
    #expect(d.peers.count == 1 && d.wakes == 1)     // It may still end by itself.
    await d.tick(2,times:8)
    try #require(d.peers.count == 2 && d.peers[0].captures == frames)
    await d.start()
    await d.tick(2,times:6)
    try #require(d.wakes == 2 && d.peers[1].creates == 1 && d.peers[1].captures == 2)
    await d.begin("new")
    let answers = d.answers
    switch late {
    case "stop": await d.bare("stop",[:],to:0)
    case "done": await d.bare("tasks",["op":"done","id":"t1","result":"Old claim"],to:0)
    case "act": await d.bare("act",["frame_id":"f_\(d.peers[1].captures)","commands":[["do":"type","text":"STALE"]]],to:0)
    default: d.emit(["type":"response.output_text.done","text":"Old answer."],to:0)
    }
    d.emit(["type":"response.completed"],to:0)
    await d.settle()
    #expect(d.typed.isEmpty && d.state == [.waiting] && d.answers == answers && d.brain.hostTurn && !d.brain.idle)
    await d.bare("act",["frame_id":"f_\(d.peers[1].captures)","commands":[["do":"type","text":"FINISH"]]])
    await d.end()
    await d.call("n2","tasks",["op":"done","id":"t1","result":"Verified FINISH"])
    await d.answer("n3","Finished.")
    #expect(d.typed == ["FINISH"] && d.state == [.done])
    await d.ask("Write NEXT.")
    await d.act("n4","NEXT")
    await d.answer("n5","Written.")
    await d.tick(2,times:60)
    #expect(d.typed == ["FINISH","NEXT"] && d.peers.count == 2 && d.answers.last == "Written.")
}

// Three connections in a row strand their check. Then the app stops replacing them.
@MainActor @Test func strandedConnectionsAreReplacedAtMostThreeTimes() async throws {
    let d = PeerDesk()
    defer { d.finish() }
    try await d.watch()
    for round in 1...4 {
        await d.tick(2,times:8)
        try #require(d.wakes == round)
        await d.begin("old\(round)")
        d.touch()
        await d.letGo()
        await d.tick(2,times:25)
        #expect(d.peers.count == min(round + 1,4))
        if round < 4 { await d.start() }
    }
    await d.tick(3,times:120)
    #expect(d.peers.count == 4 && d.wakes == 4 && d.typed.isEmpty && !d.loop.paused)
    await d.ask("Write NEXT.")
    await d.act("n1","NEXT")
    await d.answer("n2","Written.")
    #expect(d.typed == ["NEXT"])
    await d.tick(4,times:8)
    #expect(d.wakes == 5)                           // The watch goes on after the request.
}

// What keeps the old connection: hands on the Mac, the user's Stop, and a request still unanswered.
// A touch while the new one starts neither ends the session nor loses the check.
@MainActor @Test(.serialized, arguments:["held","stopped","unanswered","ended","twice","starting"])
func aConnectionIsReplacedOnlyWhenNothingElseIsOwed(why: String) async throws {
    let d = PeerDesk()
    defer { d.finish() }
    try await d.watch()
    try await d.check()
    await d.begin("old")
    d.touch()
    if why == "stopped" { try d.brain.stopTask() }
    if why != "held" { await d.letGo() }
    if why == "unanswered" { await d.ask("Write BLUE.") }
    if why == "ended" { await d.end() }
    if why == "twice" { await d.tick(2); d.touch(); #expect(d.loop.onlyWatching); await d.letGo(); #expect(!d.loop.paused) }
    await d.tick(2,times:30)
    let replaced = why == "twice" || why == "starting"
    try #require(d.peers.count == (replaced ? 2 : 1))
    switch why {
    case "held":
        #expect(d.loop.paused && d.wakes == 1)
        await d.letGo()
        await d.tick(2,times:2)
        #expect(d.peers.count == 2)
        await d.start()
    case "unanswered":
        #expect(d.wakes == 1)
        await d.act("b1","BLUE")
        await d.answer("b2","Written.")
        #expect(d.typed == ["BLUE"])
    case "starting":
        d.touch()
        #expect(d.loop.paused && d.loop.onlyWatching)
        await d.start()
        await d.letGo()
        #expect(!d.loop.paused && d.app.busy)
    case "twice": await d.start()
    default: break
    }
    await d.tick(2,times:8)
    #expect(d.wakes == (why == "stopped" ? 1 : 2))
    if why != "stopped" { await d.answer("c1","Not there yet.") }
    let typed = d.typed
    await d.ask("Write NEXT.")
    await d.act("n1","NEXT")
    await d.answer("n2","Written.")
    #expect(d.typed == typed + ["NEXT"])
}

// The same silence never sends a check over a request the user is still waiting for.
@MainActor @Test func aSilentUserRequestStillHoldsBackChecks() async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    await d.ask("Write BLUE.")
    await d.sample(2,times:60)
    #expect(d.wakes == 0)
    await d.act("BLUE")
    await d.answer("Written.")
    await d.sample(2,times:4)
    #expect(d.typed == ["BLUE"] && d.wakes == 1)
}

// A check the user's hands cut short can still ask to stop. It has no request to stop, so the
// watch goes on. The user's own Stop ends the checks until they ask for something.
@MainActor @Test(.serialized, arguments:["held","released","unnamed","button"])
func onlyTheUserStopsAWatch(from: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    try await d.check()
    d.reply(); await d.settle()
    let id = "r\(d.nextReply - 1)"
    d.takeOver()
    if from == "released" { await d.release() }
    if from == "button" { try d.brain.stopTask() }
    var stop: Object = ["type":"response.output_item.done","item":["type":"function_call","name":"stop","call_id":"halt","arguments":"{}"]]
    if from != "unnamed" { stop["response_id"] = id }
    d.emit(stop)
    d.emit(["type":"response.completed","response":["id":id]])
    await d.settle()
    if from != "released" { await d.release() }
    await d.sample(2,times:30)
    #expect(d.wakes == (from == "button" ? 1 : 2))
    if from != "button" { await d.answer("Not there yet.") }
    await d.ask("Write NEXT.")
    await d.act("NEXT")
    await d.answer("Written.")
    #expect(d.typed == ["NEXT"] && d.state == [.waiting])
}
#endif

#if DEBUG
// MARK: Audit of the follow-up

// A typed request runs an action, and then its turn ends without words or is never answered. The panel
// leaves the action and standby starts as usual. A long action and an open card keep their phase.
@MainActor @Test(arguments:["empty","unanswered","long action","card"])
func aTurnThatEndsWithoutWordsLeavesTheAction(how: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    try await d.watch()
    d.app.limits = .timed
    await d.ask("Write NEXT.")
    var released = false
    if how == "long action" { d.duringAct = { while !released, !Task.isCancelled { await Task.yield() } } }
    if how == "card" {
        await d.call("act",["needs_confirmation":true,"frame_id":"f_\(d.peer.captures)","commands":[["do":"type","text":"NEXT"]]])
        try #require(d.app.decision.pending)
        d.clock.advance(.seconds(10))
        await d.settle()
        #expect(d.app.decision.pending && !d.loop.onStandby && d.panel.contains("Approve test action?"))
        d.app.bubble.choose(true)
        await d.settle()
        #expect(d.typed == ["NEXT"])
        return
    }
    await d.act("NEXT")
    switch how {
    case "empty": d.reply(); d.emit(["type":"response.completed"]); await d.settle()
    case "unanswered": for _ in 0..<2 { d.clock.advance(.seconds(20)); await d.settle() }
    default:
        let shown = d.panel
        d.clock.advance(.seconds(70))
        await d.settle()
        #expect(d.typed.isEmpty && d.panel == shown && !d.loop.onStandby)
        released = true
        await d.settle()
        #expect(d.typed == ["NEXT"])
        return
    }
    #expect(d.typed == ["NEXT"] && !d.loop.responseInFlight && !d.loop.onStandby)
    d.clock.advance(.seconds(60))
    await d.wait { d.loop.onStandby }
    #expect(d.loop.onStandby && d.app.busy && d.panel.contains("standby"))
}

// The app lets go of a session once its call has returned. A timer of the old connection can still
// finish one step after that. It ends as cancelled. Before December 31 this read a freed session.
@MainActor @Test func aStepAfterTheSessionIsGoneEndsAsCancelled() async throws {
    let peer = WatchPeer(), executor = TandemInput.Executor(testSink:peer)
    let brain = LiveBrain(transport:peer,log:peer,capture:peer.shot,execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    weak var gone: Loop?
    do {
        let loop = Loop(executor:executor,log:peer)
        loop.settings.observeChange = true
        loop.enableObservation(brain)
        gone = loop
        #expect(gone != nil)
    }
    try #require(gone == nil)
    let observe = try #require(brain.observe)
    await #expect(throws:CancellationError.self) { _ = try await observe(100,nil) }
}

// Marks are held back only at the start of a turn inside a check. After words they stay where
// they were said, and outside a check a lone mark is heard exactly as before.
@MainActor @Test(.serialized, arguments:["after words","no check","comma"])
func marksElsewhereAreLeftAlone(when: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    d.loop.attachRequests(d.brain)
    try await d.watch()
    if when != "no check" {
        try await d.check()
        await d.answer("Not there yet.")
        try #require(d.brain.hostTurn)
    } else { try #require(!d.brain.hostTurn) }
    let requests = d.loop.requests
    func say(_ parts: [String]) { for part in parts { d.emit(["type":"session.input_transcript.delta","delta":part]) } }
    switch when {
    case "after words":
        say(["5","%",".", " then", " -", "3"])
        await d.settle()
        #expect(d.brain.currentRequest == "5%. then -3" && d.loop.requests == requests + ["5%. then -3"])
    case "no check":
        say(["-"])
        await d.settle()
        #expect(d.loop.requests == requests && d.brain.idle)       // A mark alone is no request. It waits for its words.
        say(["5"])
        await d.settle()
        #expect(d.brain.currentRequest == "-5" && d.loop.requests == requests + ["-5"])
    default:
        // A comma or question mark left over from an earlier sentence never joins a number.
        say([",","5 pages"])
        await d.settle()
        #expect(d.brain.currentRequest == "5 pages" && d.loop.requests == requests + ["5 pages"])
    }
    d.emit(["type":"session.delegation.created","delegation":["response_id":"r\(d.nextReply)"]])
    await d.act("SPOKEN")
    await d.answer("Done.")
    await d.ask("Write NEXT.")
    await d.act("NEXT")
    await d.answer("Written.")
    #expect(d.typed == ["SPOKEN","NEXT"])
}

// The user says "stop" while a check's reply is open, and that reply calls stop. Nothing was
// running, so stop says so and the model has the turn. The watch stays, and the words arrive once.
@MainActor @Test func aSpokenStopEndsACutOffCheck() async throws {
    let d = WatchDesk()
    defer { d.finish() }
    var answers = [String]()
    let shown = d.loop.onAnswer
    d.loop.onAnswer = { answers.append($0); shown?($0) }
    d.loop.attachRequests(d.brain)
    try await d.watch()
    try await d.check()
    d.reply(); await d.settle()
    let id = "r\(d.nextReply - 1)", creates = d.peer.creates, requests = d.loop.requests
    d.emit(["type":"session.input_transcript.delta","delta":"stop"])
    d.emit(["type":"response.output_item.done","response_id":id,
            "item":["type":"function_call","name":"stop","call_id":"halt","arguments":"{}"]])
    d.emit(["type":"response.completed","response":["id":id]])
    await d.settle()
    #expect(d.output("halt").contains("stopped") && d.peer.creates == creates + 1)
    await d.answer("Okay, stopped.")
    #expect(answers.last == "Okay, stopped." && d.panel.contains("Okay, stopped."))
    #expect(d.loop.requests == requests + ["stop"],"\(d.loop.requests)")
    await d.quiet()
    let handed = d.peer.texts.filter { $0.contains("The user's words: stop") }.count
    #expect(handed <= 1 && d.peer.creates == creates + 1 + handed)
    if handed == 1 { await d.answer("Okay, stopped.") }
    #expect(d.loop.requests == requests + ["stop"] && d.brain.idle,"\(d.loop.requests)")
    await d.ask("Write NEXT.")
    await d.act("NEXT")
    await d.answer("Written.")
    #expect(d.typed == ["NEXT"] && d.state == [.waiting])
}

// The same two cases while the app is still busy with the check's action, so the reader is
// ahead of the turn that will take up the words.
@MainActor @Test(.serialized, arguments:["percent","stop"])
func wordsReadAheadOfTheirTurn(kind: String) async throws {
    let d = WatchDesk()
    defer { d.finish() }
    var answers = [String]()
    let shown = d.loop.onAnswer
    d.loop.onAnswer = { answers.append($0); shown?($0) }
    d.loop.attachRequests(d.brain)
    try await d.watch()
    try await d.check()
    var released = false
    d.duringAct = { while !released { await Task.yield() } }
    d.reply()
    let id = "r\(d.nextReply - 1)"
    d.emit(["type":"response.output_item.done","item":["type":"function_call","name":"act","call_id":"busy",
            "arguments":"{\"frame_id\":\"f_\(d.peer.captures)\",\"commands\":[{\"do\":\"type\",\"text\":\"FINISH\"}]}"]])
    await d.settle()
    try #require(d.brain.hostTurn && !d.brain.idle)
    let requests = d.loop.requests
    if kind == "percent" {
        d.emit(["type":"session.input_transcript.delta","delta":"5"])
        d.emit(["type":"session.input_transcript.delta","delta":"%"])
        await d.settle()
        try #require(d.brain.hostTurn)          // The words have been read and not yet taken up.
        released = true
        await d.settle()
        #expect(d.typed == ["FINISH"] && d.told("5%") == 1)
    } else {
        d.emit(["type":"session.input_transcript.delta","delta":"stop"])
        d.emit(["type":"response.output_item.done","response_id":id,
                "item":["type":"function_call","name":"stop","call_id":"halt","arguments":"{}"]])
        await d.settle()
        try #require(d.brain.hostTurn && d.output("halt").isEmpty)      // Answered when the running action has ended.
        released = true
        await d.settle()
        #expect(d.output("halt").contains("stopped"))
    }
    d.emit(["type":"response.completed","response":["id":id]])
    await d.settle()
    await d.answer("Okay.")
    let words = kind == "percent" ? "5%" : "stop"
    #expect(answers.last == "Okay." && d.loop.requests == requests + [words],"\(d.loop.requests)")
    let typed = d.typed
    await d.ask("Write NEXT.")
    await d.act("NEXT")
    await d.answer("Written.")
    #expect(d.typed == typed + ["NEXT"] && d.state == [.waiting])
}

// Live announced a response for spoken words and a touch cancelled it before it began. It never
// begins. Once the words have been answered, later touches only defer the watch.
@MainActor @Test func aCancelledAnnouncementDoesNotHoldTheWatch() async throws {
    let d = WatchDesk()
    defer { d.finish() }
    d.loop.attachRequests(d.brain)
    try await d.watch()
    d.emit(["type":"session.input_transcript.delta","delta":"Read the title"])
    await d.settle()
    d.emit(["type":"session.delegation.created","delegation":["response_id":"ghost"]])
    await d.settle()
    d.takeOver()
    #expect(!d.loop.onlyWatching)               // The words are still owed an answer.
    await d.release()
    try #require(!d.loop.paused)
    await d.answer("The title is REPORT.")
    await d.answer("The title is REPORT.")      // The announced response was dropped, so one reminder came.
    for _ in 0..<25 { d.clock.advance(.seconds(1)); await d.settle() }
    try #require(d.brain.idle)
    d.takeOver()
    #expect(d.loop.onlyWatching && d.panel.contains("Watches resume when input is quiet"))
    await d.release()
    await d.sample(2,times:4)
    #expect(d.wakes == 1 && !d.loop.paused)
    await d.answer("Not there yet.")
    await d.ask("Write NEXT.")
    await d.act("NEXT")
    await d.answer("Written.")
    #expect(d.typed == ["NEXT"])
}
#endif

// MARK: Audit of the replacement
private extension PeerDesk {
    var panel: String {
        let scroll = app.bubble.views[1].subviews.compactMap { $0 as? NSScrollView }.first
        return ((scroll?.documentView as? NSTextView)?.string ?? "").replacingOccurrences(of:"\n",with:" | ")
    }
    func replaced() -> Int { log.rows.filter { $0["type"] as? String == "peer_replaced" }.count }
    func call(_ name: String, _ fields: Object, response: String? = nil, to peer: Int) {
        let text = String(decoding:try! JSONSerialization.data(withJSONObject:fields),as:UTF8.self)
        var event: Object = ["type":"response.output_item.done","item":["type":"function_call","name":name,"call_id":"q\(Int.random(in:1000...9999))","arguments":text]]
        event["response_id"] = response
        emit(event,to:peer)
    }
    func late(_ kind: String, to peer: Int) {
        let frame = "f_\(peers[peer].captures)"
        switch kind {
        case "stop": call("stop",[:],to:peer)
        case "done": call("tasks",["op":"done","id":"t1","result":"Old claim"],to:peer)
        case "act": call("act",["frame_id":frame,"commands":[["do":"type","text":"STALE"]]],to:peer)
        case "look": call("look",[:],to:peer)
        case "text": emit(["type":"response.output_text.done","text":"Old answer."],to:peer)
        case "named-stop": emit(["type":"response.created","response":["id":"zz"]],to:peer); call("stop",[:],response:"zz",to:peer)
        case "named-act":
            emit(["type":"response.created","response":["id":"zz"]],to:peer)
            call("act",["frame_id":frame,"commands":[["do":"type","text":"STALE"]]],response:"zz",to:peer)
        case "named-done":
            emit(["type":"response.created","response":["id":"zz"]],to:peer)
            call("tasks",["op":"done","id":"t1","result":"Old claim"],response:"zz",to:peer)
        case "delegation": emit(["type":"session.delegation.created","delegation":["response_id":"dz"]],to:peer)
        case "transcript": emit(["type":"session.input_transcript.delta","delta":"write RED now"],to:peer)
        case "completed": emit(["type":"response.completed"],to:peer)
        default: emit(["type":"error","error":["message":"boom"]],to:peer)
        }
    }
    func strand(started: Bool = true) async throws {
        try await watch()
        try await check()
        if started { await begin("old") }
        touch()
        await letGo()
        try #require(!loop.paused)
    }
}

// The old connection had sent this just before it was closed, and nothing had read it yet.
@MainActor @Test(.serialized, arguments:["stop","done","act","text","named-stop","named-done","named-act","transcript"])
func whatAClosedConnectionHadAlreadySentReachesNothing(late: String) async throws {
    let d = PeerDesk()
    defer { d.finish() }
    try await d.strand()
    await d.tick(2,times:17)
    try #require(d.peers.count == 1)
    d.clock.advance(.seconds(5))
    let answers = d.answers, requests = d.loop.requests
    d.late(late,to:0)
    d.loop.considerRenewal()
    await d.settle()
    try #require(d.peers.count == 2)
    #expect(d.log.rows.last { $0["type"] as? String == "connection_ended" }?["planned"] as? Bool == true)
    await d.start()
    await d.tick(2,times:8)
    #expect(d.typed.isEmpty && d.state == [.waiting] && d.answers == answers && d.loop.requests == requests)
    #expect(d.app.busy && !d.loop.paused && !d.panel.contains("Stopped"))
    #expect(d.wakes == 2 && d.peers[1].creates == 1 && d.brain.hostTurn)
    #expect(!d.peers[1].texts.contains { $0.contains("RED") })
}

// Three connections were replaced. The fourth answers its check, so a later stranded check
// is replaced again.
@MainActor @Test func anAnswerStartsTheCountAgain() async throws {
    let d = PeerDesk()
    defer { d.finish() }
    try await d.watch()
    for round in 1...3 {
        await d.tick(2,times:8)
        try #require(d.wakes == round)
        await d.begin("old\(round)")
        d.touch()
        await d.letGo()
        await d.tick(2,times:25)
        try #require(d.peers.count == round + 1)
        await d.start()
    }
    await d.tick(2,times:8)
    try #require(d.wakes == 4 && d.brain.hostTurn)
    await d.answer("c1","Not there yet.")
    for step in 0..<40 where !(d.brain.hostTurn && !d.brain.idle) { await d.tick(UInt32(10 + step),times:3) }
    try #require(d.brain.hostTurn && !d.brain.idle)
    await d.begin("old4")
    d.touch()
    await d.letGo()
    await d.tick(2,times:25)
    #expect(d.peers.count == 5)
}

// A check was cut off and its reply ended. The next check's reply is slow and nobody touches
// the Mac. That connection is kept.
@MainActor @Test func aSlowCheckKeepsItsConnection() async throws {
    let d = PeerDesk()
    defer { d.finish() }
    try await d.strand()
    await d.end()
    await d.tick(2,times:8)
    try #require(d.wakes == 2 && d.brain.hostTurn)
    await d.begin("slow")
    await d.tick(2,times:90)
    #expect(d.peers.count == 1 && d.wakes == 2)
    await d.bare("tasks",["op":"wait","id":"t1","condition":"READY appears"])
    await d.end()
    await d.answer("s2","Not there yet.")
    #expect(d.state == [.waiting] && d.peers.count == 1)
}

// The new connection fails to start twice. The app waits, tries again, and the check still happens.
// If it keeps failing the session ends the way a lost connection does.
@MainActor @Test(.serialized, arguments:[2,40])
func aReplacementThatCannotConnect(failures: Int) async throws {
    let d = PeerDesk()
    defer { d.finish() }
    try await d.strand()
    await d.tick(2,times:19)
    try #require(d.peers.count == 1)
    d.refusals = failures
    for _ in 0..<120 where d.peers.count == 1 && d.app.busy { await d.tick(2) }
    #expect(d.replaced() == 1)
    if failures == 2 {
        try #require(d.peers.count == 2 && d.refusals == 0)
        await d.start()
        await d.tick(2,times:8)
        #expect(d.wakes == 2 && d.typed.isEmpty)
    } else {
        #expect(d.peers.count == 1 && !d.app.busy && d.refusals > 0 && d.panel.contains("couldn’t finish"))
    }
}
