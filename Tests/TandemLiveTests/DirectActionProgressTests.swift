import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

@MainActor private final class DirectActionReceiver: EventPoster {
    var events = [OSEvent]()
    func post(_ event: OSEvent) { events.append(event) }
}

// One fresh local proposal after a clean start or losing a previous send's result.
// Count the events at the synthetic receiver independently of the tool reply.
@MainActor @Test(arguments:[false,true], ["w","q","correction"])
func directActionAfterUncertainSend(lost: Bool, action: String) async throws {
    let receiver = DirectActionReceiver(), t = Talk(poster:receiver)
    defer { t.loop.stop() }
    try await t.start()
    t.line.legacyActions = false
    if lost {
        try await t.loop.submit("Send the earlier note.")
        try await t.look("inspect")
        let raw = #"{"frame_id":"old","commands":[{"do":"key","chord":"return"}],"effect":"external","send":{"kind":"message","recipient":"Earlier","authority":"ordinary"}}"#
        let prior = try JSONDecoder().decode(Act.self,from:Data(raw.utf8))
        try #require(t.loop.guardEffect(prior,approved:true) == nil)
        t.loop.effectFinished(BatchResult([.ok]))
        try await t.drop()
        t.line.legacyActions = false
    }
    try #require((t.loop.ledger.uncertainNote() != nil) == lost)
    let edit = action == "correction"
    let text = "Correction: meet by the north entrance at noon on Friday instead of ten."
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{23},
        appName:{ edit ? "Composer" : "News" },
        focus:{ edit ? ("AXTextArea","Message","Draft") : ("AXGroup","","News") })
    t.loop.enableTakeover(t.brain,bridge:bridge)
    var reviews = 0, results = [BatchResult]()
    t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { _ in
        reviews += 1
        return false
    }
    t.dispatch = { [unowned t] act,approved in
        if let held = t.loop.guardEffect(act,approved:approved) { return held }
        let result = await bridge.run(act,ticket:t.reviewExecutor.generation,confirmed:approved)
        t.loop.effectFinished(result)
        results.append(result)
        return result
    }
    let request = edit ? "Type this correction. " + text : (action == "q" ? "Quit News." : "Close the News window.")
    try await t.say(request)
    t.delegate("next")
    try await t.look("next")
    let frame = "f_\(t.line.frames)"
    bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:screen))
    let command: Object = edit ? ["do":"type","text":text] : ["do":"key","chord":"cmd+" + action]
    let packet: Object = ["frame_id":frame,"commands":[command],"effect":"none"]
    let start = t.clock.now
    try await t.plain("local",arguments:String(decoding:JSONSerialization.data(withJSONObject:packet),as:UTF8.self))
    #expect(t.clock.now == start && reviews == 0)
    #expect(results.count == 1 && results.first?.results == [.ok])
    try await t.look("after")
    #expect(t.line.executed.count == 1 && reviews == 0)
    if edit {
        #expect(text.count == 72)
        let typed = receiver.events.filter { $0.kind == .keyDown }.compactMap(\.text).joined()
        #expect(typed == text && receiver.events.count == 2 * text.count)
        #expect(results.first?.posted_characters == text.count)
    } else {
        let cmd = Keys.flags(for:["cmd"])
        #expect(receiver.events == [OSEvent(.keyDown,key:"cmd",flags:cmd),
                                    OSEvent(.keyDown,key:action,flags:cmd),
                                    OSEvent(.keyUp,key:action,flags:cmd),
                                    OSEvent(.keyUp,key:"cmd")])
    }
    await t.finish()
}
