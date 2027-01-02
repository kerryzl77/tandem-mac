import Foundation
import Testing
import ClockSupport
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

@MainActor private final class SurfaceReceiver: EventPoster {
    var events = [OSEvent]()
    func post(_ event: OSEvent) { events.append(event) }
}

// Vary what the app exposes separately from what the model supplies. The
// receiver sees only the actual key and pointer events at the executor sink.
@MainActor @Test(arguments:["message","assistant","submit"],
    ["named","alias","hidden","opaque"].flatMap { surface in
        ["click","enter","command+ret","ctrl+enter"].map { surface + "/" + $0 }
    })
func firstExternalActionAcrossSurfaces(kind: String, route: String) async throws {
    let parts = route.components(separatedBy:"/")
    let surface = parts[0], action = parts[1]
    let receiver = SurfaceReceiver(), t = Talk(poster:receiver)
    defer { t.loop.stop() }
    let named = surface == "named" || surface == "alias"
    let opaque = surface == "opaque"
    let app = ["named":"Studio 34","alias":"Δέλτα","hidden":"Mesa & Co","opaque":"手帖"][surface]!
    let target = kind == "assistant" ? "Research desk" : "North team"
    let body = kind == "assistant" ? "Summarize the agenda." : "Meet at the library."
    let screen = DisplayGeometry(id:3,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{42},appName:{ app },
        targetAt:{ _ in opaque ? nil : ClickTarget(app:app,window:target,role:"AXButton",
            label:surface == "alias" ? "Continuar" : "→",windowID:32) },
        messageField:{ _ in named && kind != "submit" },
        focus:{ opaque ? ("","","") : ("AXTextArea",named ? target : "",app) },
        draft:{ named ? body : nil })
    let decision = Decision(clock:t.clock)
    var cards = [Int](), ticks = [Int]()
    t.loop.describeConfirmation = true
    try await t.start()
    t.line.legacyActions = false
    t.loop.enableTakeover(t.brain,bridge:bridge)
    t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned t] _ in
        guard t.loop.timedReview else { Issue.record("Unexpected explicit approval"); return false }
        cards.append(t.loop.reviewSeconds)
        let accepted = await decision.ask(seconds:t.loop.reviewSeconds,countdown:{ left in
            ticks.append(left)
            return true
        })
        t.loop.reviewSource = decision.source.rawValue
        return accepted
    }
    t.dispatch = { [unowned t] act,approved in
        if let held = t.loop.guardEffect(act,approved:approved) { return held }
        let result = await bridge.run(act,ticket:t.reviewExecutor.generation,confirmed:approved)
        t.loop.effectFinished(result)
        return result
    }

    let request = kind == "submit" ? "Submit this form." : "Send this to \(target)."
    try await t.loop.submit(request)
    try await t.look("inspect")
    let frame = "f_\(t.line.frames)"
    bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:screen))
    let command: Object = action == "click" ? ["do":"click","x":43,"y":61] : ["do":"key","chord":action]
    var packet: Object = ["frame_id":frame,"commands":[command],"effect":"external"]
    if kind != "submit" {
        var send: Object = ["kind":kind]
        if named { send["recipient"] = surface == "alias" ? "@desk" : target }
        if surface == "named" { send["body"] = body }
        packet["send"] = send
    }
    let json = String(decoding:try JSONSerialization.data(withJSONObject:packet),as:UTF8.self)
    var done = false
    let start = t.clock.now
    let job = Task { @MainActor in
        defer { done = true }
        try await t.plain("first",arguments:json)
    }
    defer { job.cancel() }
    for second in 0..<5 {
        try await t.until("visible countdown") { done || (decision.pending && t.clock.waiting(in:.seconds(1))) }
        try #require(!done && cards == [5])
        #expect(ticks.count == second && receiver.events.isEmpty)
        t.clock.advance(.seconds(1))
    }
    try await t.until("first action result") { done }
    try await job.value
    #expect(decision.source == .countdown && ticks == [4,3,2,1,0])
    #expect(t.clock.now - start == .seconds(5))
    try await t.look("after")
    #expect(cards == [5] && t.line.executed.count == 1)
    if action == "click" {
        let clicks = receiver.events.filter { $0.kind != .mouseMove }
        #expect(clicks.map(\.kind) == [.mouseDown,.mouseUp])
        #expect(clicks.allSatisfy { $0.x == 43 && $0.y == 61 })
    } else {
        let modifier = action == "enter" ? nil : (action == "command+ret" ? "cmd" : "control")
        let flags = modifier.map { Keys.flags(for:[$0]) } ?? 0
        var expected = [OSEvent(.keyDown,key:"return",flags:flags),OSEvent(.keyUp,key:"return",flags:flags)]
        if let modifier {
            expected.insert(OSEvent(.keyDown,key:modifier,flags:flags),at:0)
            expected.append(OSEvent(.keyUp,key:modifier))
        }
        #expect(receiver.events == expected)
    }
    await t.finish()
}
