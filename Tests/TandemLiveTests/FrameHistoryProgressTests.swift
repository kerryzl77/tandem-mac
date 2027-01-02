import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// A response may name a picture it already received, even with a newer look.
// Exercise the transport reader, LiveBrain, review and actual bridge and fake receiver.
@MainActor private final class FrameHistoryRig {
    let w = Withdrawal()
    var t: Talk { w.t }
    var timers = [Int]()
    var current: String { "f_\(t.line.frames)" }
    @discardableResult func record() -> String {
        w.bridge.record(id:current,mapping:Mapping(shotW:100,shotH:100,display:w.screen))
        return current
    }
    func start(send: Bool = false, click: Bool = false) async throws {
        try await w.start(source:"voice",request:send ? "Send the draft." : (click ? "Click the editor." : "Type two letters."))
        t.decide = t.loop.reviewHandler(bridge:w.bridge,denyRisky:false) { [unowned self] _ in
            timers.append(t.loop.timedReview ? t.loop.reviewSeconds : 0)
            t.clock.advance(.seconds(t.loop.reviewSeconds))
            t.loop.reviewSource = "countdown"
            return true
        }
        record()
    }
    func takeover() async throws {
        let before = t.line.frames
        t.created("running")
        try await t.drain()
        t.loop.onPause = { _ in }
        t.reviewExecutor.observe(.init(kind:.mouseDown,time:7))
        #expect(throws:InputFailure.interrupted) { try t.loop.checkInput() }
        try #require(t.loop.paused && t.brain.paused)
        t.line.emit(["type":"response.completed","response":["id":"running"]])
        try await t.drain()
        try #require(t.loop.resume(control:.quiet))
        try await t.loop.reassess()
        try await t.drain()
        try #require(!t.loop.paused && !t.brain.paused && t.line.frames > before)
        record()
    }
    func watch() async throws {
        var observations = 0
        t.brain.observe = { _,_ in observations += 1; return ScreenChange(.timeout,totalMs:100) }
        t.created("watch")
        t.line.emit(["type":"response.output_item.done","response_id":"watch",
                     "item":["type":"function_call","name":"look","arguments":#"{"change_ms":100}"#,"call_id":"watch"]])
        t.line.emit(["type":"response.completed","response":["id":"watch"]])
        try await t.until("completed watch result") { output("watch") != nil }
        try await t.drain()
        try #require(observations == 1)
        record()
    }
    func output(_ call: String) -> [Object]? {
        let item = t.line.sent.compactMap { $0["item"] as? Object }.last { $0["call_id"] as? String == call }
        return item?["output"] as? [Object]
    }
    func result(_ call: String) throws -> Object {
        let text = try #require(output(call)?.first?["text"] as? String)
        return try #require(JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object)
    }
    func args(_ frame: String, send: Bool = false) throws -> String {
        let command: Object = send ? ["do":"click","x":60,"y":30] : ["do":"type","text":"ab"]
        var packet: Object = ["frame_id":frame,"commands":[command],"effect":send ? "external" : "none"]
        if send { packet["send"] = ["kind":"message","recipient":w.box.to,"body":w.box.body] }
        return String(decoding:try JSONSerialization.data(withJSONObject:packet),as:UTF8.self)
    }
}

@MainActor @Test(arguments:["clean","takeover","watch"], ["latest","prior","latestSend","priorSend"])
func frameAfterSettledInterruption(history: String, route: String) async throws {
    let rig = FrameHistoryRig(), t = rig.t
    defer { t.loop.stop() }
    let send = route.hasSuffix("Send")
    try await rig.start(send:send)
    if history == "takeover" { try await rig.takeover() }
    if history == "watch" { try await rig.watch() }
    try await t.look("first")
    let prior = rig.record()
    try await t.look("second")
    let latest = rig.record()
    try #require(prior != latest && t.line.executed.isEmpty)
    let named = route.hasPrefix("prior") ? prior : latest
    try await t.plain("newAction",arguments:rig.args(named,send:send))
    let result = try rig.result("newAction")
    let reason = result["reason"] as? String ?? "none"
    let image = rig.output("newAction")?.last?["type"] as? String == "input_image"
    print("FRAME \(history) \(route) \(named) latest=\(latest) reason=\(reason) executed=\(t.line.executed.count) image=\(image) cards=\(rig.timers.count) posts=\(rig.w.box.posts.count) text=\(rig.w.box.typed.count)")
    #expect(t.line.executed.map(\.frame_id) == [named] && image, "Result reason: \(reason)")
    #expect(rig.timers == (send ? [5] : []))
    #expect(rig.w.box.posts.count == (send ? 1 : 0))
    #expect(rig.w.box.typed == (send ? "" : "ab"))
    await t.finish()
}

@MainActor @Test(arguments:["oldResponse","oldPicture"])
func frameBeforeTakeoverCannotAct(route: String) async throws {
    let rig = FrameHistoryRig(), t = rig.t
    defer { t.loop.stop() }
    try await rig.start()
    let old = rig.current
    try await rig.takeover()
    let resumed = rig.current
    if route == "oldResponse" {
        // Retired response spoofs a valid current frame.
        t.line.emit(["type":"response.output_item.done","response_id":"running",
                     "item":["type":"function_call","name":"act","arguments":try rig.args(resumed),"call_id":"retired"]])
        try await t.drain()
    } else {
        try await t.plain("before",arguments:rig.args(old))
        let result = try rig.result("before")
        #expect(result["reason"] as? String == "stale_frame" || result["frame_id"] != nil)
    }
    #expect(rig.w.box.typed.isEmpty && rig.w.box.posts.isEmpty && rig.timers.isEmpty)
    try await t.look("after")
    try await t.plain("current",arguments:rig.args(rig.record()))
    #expect(rig.w.box.typed == "ab")
    await t.finish()
}

@MainActor @Test func frameReassessmentReturnsPictureWithoutReplay() async throws {
    let rig = FrameHistoryRig(), t = rig.t
    defer { t.loop.stop() }
    try await rig.start()
    let old = rig.current
    // The named capture had a second display. The live bridge now reports
    // only the first display. The front process and the executor ticket match.
    let extra = DisplayGeometry(id:2,x:100,y:0,widthPt:100,heightPt:100,scale:1)
    let mapping = Mapping(shotW:100,shotH:100,display:rig.w.screen)
    rig.w.bridge.record(FrameRecord(id:old,mapping:mapping,layout:[rig.w.screen,extra]))
    try await t.plain("changedLayout",arguments:rig.args(old))
    let result = try rig.result("changedLayout")
    let rows = try #require(result["results"] as? [Object])
    #expect(rows.first?["code"] as? String == "stale_context")
    #expect(rig.output("changedLayout")?.last?["type"] as? String == "input_image")
    let next = try #require(result["frame_id"] as? String)
    #expect(next != old && next == rig.current)
    try await t.drain()
    #expect(rig.w.box.typed.isEmpty && t.line.executed.count == 1)
    try await t.plain("corrected",arguments:rig.args(rig.record()))
    #expect(rig.w.box.typed == "ab" && t.line.executed.count == 2)
    await t.finish()
}

// A change to frontmost PID alone, with no keyboard or mouse takeover,
// display change, queued old response, or newer instruction.
@MainActor @Test(arguments:["type","click","send"])
func frameAfterForegroundChangeAlone(action: String) async throws {
    let rig = FrameHistoryRig(), t = rig.t
    defer { t.loop.stop() }
    let send = action == "send"
    try await rig.start(send:send,click:action == "click")
    let frame = rig.current, ticket = t.reviewExecutor.generation
    let old = rig.w.box.pid
    rig.w.box.pid = old + 1
    try #require(!t.loop.paused && t.reviewExecutor.generation == ticket)
    let arguments: String
    if action == "click" {
        arguments = #"{"frame_id":"\#(frame)","effect":"none","commands":[{"do":"click","x":20,"y":70}]}"#
    } else {
        arguments = try rig.args(frame,send:send)
    }
    try await t.plain("freshCall",arguments:arguments)
    let result = try rig.result("freshCall")
    let rows = try #require(result["results"] as? [Object])
    let code = rows.first?["code"] as? String ?? "none"
    print("FOREGROUND \(action) code=\(code) cards=\(rig.timers.count) posts=\(rig.w.box.posts.count) clicks=\(rig.w.box.other) text=\(rig.w.box.typed.count)")
    #expect(rows.count == 1 && rows.first?["status"] as? String == "succeeded")
    #expect(rig.timers == (send ? [5] : []))
    #expect(rig.w.box.posts.count == (send ? 1 : 0))
    #expect(rig.w.box.typed == (action == "type" ? "ab" : ""))
    #expect(rig.w.box.other == (action == "click" ? 1 : 0))
    await t.finish()
}
