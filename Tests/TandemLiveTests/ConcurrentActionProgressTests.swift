import Foundation
import Testing
import ClockSupport
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

@MainActor private final class ConcurrentReceiver: EventPoster {
    struct Target: Equatable {
        var body = "Ready by noon"
        var label = "Share"
        var recipient = "Lake group"
        var window = 21
    }
    var target = Target()
    var posts = [Target]()
    func post(_ event: OSEvent) {
        if event.kind == .mouseUp && event.x == 49 && event.y == 38 ||
            event.kind == .keyDown && event.key == "return" && event.flags == Keys.flags(for:["cmd"]) {
            posts.append(target)
        }
    }
}

// A newer capture may already be at the bridge while the model still sees
// the previous frame. During some countdowns the focused app changes on the same display.
@MainActor @Test(arguments:["baseline","twoTasks","recent","both"],
    ["unchanged","body","label","recipient","window","all","cancel"].flatMap { change in
        ["click","keyboard"].map { change + "/" + $0 }
    })
func concurrentFirstActionAcrossFrames(context: String, route: String) async throws {
    let change = route.components(separatedBy:"/")[0]
    let twoTasks = context == "twoTasks" || context == "both"
    let receiver = ConcurrentReceiver(), t = Talk(poster:receiver)
    defer { t.loop.stop() }
    let screen = DisplayGeometry(id:3,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let mapping = Mapping(shotW:100,shotH:100,display:screen)
    var front: pid_t = 42
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{front},appName:{"Studio"},
        targetAt:{ _ in ClickTarget(app:"Studio",window:"Page \(receiver.target.window)",role:"AXButton",
                                   label:receiver.target.label,windowID:receiver.target.window) },
        messageField:{ _ in true },
        focus:{ ("AXTextArea",receiver.target.label + " " + receiver.target.recipient,"Page \(receiver.target.window)") },
        draft:{ receiver.target.body })
    let decision = Decision(clock:t.clock)
    var cards = 0, ticks = [Int]()
    t.loop.describeConfirmation = true
    try await t.start()
    t.line.legacyActions = false
    t.loop.enableTakeover(t.brain,bridge:bridge)
    t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned t] _ in
        cards += 1
        guard t.loop.timedReview && t.loop.reviewSeconds == 5 else {
            Issue.record("Expected the ordinary five-second card")
            return false
        }
        let yes = await decision.ask(seconds:t.loop.reviewSeconds,countdown:{ ticks.append($0); return true })
        t.loop.reviewSource = decision.source.rawValue
        // The countdown has returned. The bridge has yet to check the frame and dispatch.
        if ["body","all","cancel"].contains(change) { receiver.target.body = "Ready by Friday" }
        if ["label","all","cancel"].contains(change) { receiver.target.label = "Publish" }
        if ["recipient","all","cancel"].contains(change) { receiver.target.recipient = "Park group" }
        if ["window","all","cancel"].contains(change) { receiver.target.window += 1 }
        if ["all","cancel"].contains(change) { front = 43 }
        return yes
    }
    t.dispatch = { [unowned t] act,approved in
        if let held = t.loop.guardEffect(act,approved:approved) { return held }
        let result = await bridge.run(act,ticket:t.reviewExecutor.generation,confirmed:approved)
        t.loop.effectFinished(result)
        return result
    }
    try await t.loop.submit(twoTasks ? "Check the map and send this draft." : "Send this draft.")
    if twoTasks {
        try await t.create("Check the map")
        try await t.create("Send this draft")
    }
    try await t.look("visible")
    let frame = "f_\(t.line.frames)"
    bridge.record(id:frame,mapping:mapping)
    if context == "recent" || context == "both" {
        bridge.record(id:"next-capture",mapping:mapping)
    }
    try #require(t.loop.openTasks == (twoTasks ? 2 : 0))
    let command: Object = route.hasSuffix("/click") ? ["do":"click","x":49,"y":38] : ["do":"key","chord":"cmd+return"]
    let original = receiver.target
    let send: Object = ["kind":"message","recipient":original.recipient,"body":original.body]
    let packet: Object = ["frame_id":frame,"commands":[command],"effect":"external","send":send]
    let json = String(decoding:try JSONSerialization.data(withJSONObject:packet),as:UTF8.self)
    let start = t.clock.now
    var done = false
    let job = Task { @MainActor in
        defer { done = true }
        try await t.plain("newProposal",arguments:json)
    }
    defer { job.cancel() }
    for elapsed in 0..<5 {
        try await t.until("countdown") { done || (decision.pending && t.clock.waiting(in:.seconds(1))) }
        try #require(!done && cards == 1)
        #expect(ticks.count == elapsed && receiver.posts.isEmpty)
        if elapsed == 4 && change == "cancel" { decision.resolve(false,source:.escape) }
        else { t.clock.advance(.seconds(1)) }
    }
    try await t.until("proposal result") { done }
    try await job.value
    let cancelled = change == "cancel"
    #expect(t.clock.now - start == .seconds(cancelled ? 4 : 5))
    #expect(ticks == (cancelled ? [4,3,2,1] : [4,3,2,1,0]))
    #expect((receiver.target != original) == (change != "unchanged"))
    #expect(receiver.posts == (cancelled ? [] : [receiver.target]))
    try await t.look("after")
    #expect(cards == 1 && receiver.posts.count == (cancelled ? 0 : 1))
    await t.finish()
}
