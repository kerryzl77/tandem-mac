import Foundation
import Testing
@testable import TandemInput
@testable import TandemCore
@testable import TandemLive
@testable import TandemSession

// Eight ordinary requests in one session, each proposed once. They differ in
// length, script, button name, app, window, key and readability, so a refusal
// that depends on any of them stops at least one request.
@MainActor @Test(arguments:["steady","after a lost result"],["unchanged","label","recipient","window","draft"])
func everyRequestInASessionGetsItsTimer(history:String, swap:String) async throws {
    let w = Withdrawal(readable:true), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:"voice",request:"Start")
    if history != "steady" {
        let raw = #"{"frame_id":"old","commands":[{"do":"key","chord":"return"}],"effect":"external","send":{"kind":"message","recipient":"Earlier","authority":"ordinary"}}"#
        let prior = try JSONDecoder().decode(Act.self,from:Data(raw.utf8))
        try #require(t.loop.guardEffect(prior,approved:true) == nil)
        t.loop.effectFinished(BatchResult([.interrupted]))
        try await t.drop()
        t.line.legacyActions = false
    }
    typealias Ask = (app:String,pid:pid_t,window:Int,to:String,said:String,body:String,button:String?,press:Object,kind:String)
    let click:Object = ["do":"click","x":60,"y":30], second:Object = ["do":"click","x":80,"y":30], enter:Object = ["do":"key","chord":"return"]
    let asks:[Ask] = [
        ("Courier",1,4,"Robin","Robin","Hi",nil,click,"message"),
        ("Courier",1,4,"Robin","Robin",String(repeating:"A longer note about the plan. ",count:80),nil,enter,"message"),
        ("Workbench",23,9,"Build agent","the build agent","Run the tests",nil,enter,"assistant"),
        ("Workbench",23,11,"Build agent","Build agent","Buy milk, pay Sam back, delete the old draft",nil,click,"assistant"),
        ("Paper",31,5,"陈静","Chen Jing","明天见",nil,click,"message"),
        ("Paper",31,5,"","Everyone","Notes attached",nil,click,"attachment"),
        ("Courier",1,4,"Robin","Robin","See you",  "Upgrade",second,"message"),
        ("Courier",1,4,"Robin","Robin","One more","Subscribe",second,"message"),
    ]
    var quickest = Duration.seconds(60)
    for (i,ask) in asks.enumerated() {
        let name = "ask\(i)"
        w.box.app = ask.app; w.box.pid = ask.pid; w.box.window = ask.window
        w.box.to = ask.to; w.box.body = ask.body; w.box.second = ask.button; w.box.posts = []
        try await w.turn(name,i % 2 == 0 ? "Send." : "Okay, now send the one on screen to them please, thanks.")
        let frame = "f_\(t.line.frames)"
        w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:w.screen))
        let send:Object = ["kind":ask.kind,"authority":"ordinary","recipient":ask.said,"body":ask.body]
        let packet:Object = ["frame_id":frame,"commands":[ask.press],"effect":"external","send":send]
        var cards = 0
        t.decide = t.loop.reviewHandler(bridge:w.bridge,denyRisky:false) { [unowned t] _ in
            cards += 1
            #expect(t.loop.timedReview,"\(name) must count down")
            t.clock.advance(.seconds(t.loop.reviewSeconds))
            t.loop.reviewSource = "countdown"
            switch swap {
            case "label": w.box.second = "Nine"
            case "recipient": w.box.to = "Someone else"
            case "window": w.box.window += 1
            case "draft": w.box.body += "!"
            default: break
            }
            return true
        }
        let start = t.clock.now, wall = ContinuousClock.now
        try await t.plain("act-\(name)",arguments:String(decoding:JSONSerialization.data(withJSONObject:packet),as:UTF8.self))
        if cards == 1 { quickest = min(quickest,ContinuousClock.now - wall) }
        #expect(cards == 1,"\(name)")
        #expect(t.clock.now - start == .seconds(5),"\(name)")
        #expect(w.box.posts.count == 1,"\(name)")
        try await t.look("after-\(name)")
        #expect(cards == 1 && w.box.posts.count == 1,"\(name)")
        try await w.answer("Done.")
    }
    // The fastest of eight, so a busy machine cannot fail this. Added real waiting does.
    #expect(quickest < .milliseconds(250))
    await t.finish()
}

// Three different messages for one spoken request, then a click and typing in one step.
@MainActor @Test func oneRequestCanSendThreeTimesAndTypeAtOnce() async throws {
    let w = Withdrawal(readable:true), t = w.t
    defer { t.loop.stop() }
    try await w.start(source:"voice",request:"Start")
    try await w.turn("both","Tell Robin, Kim and Lee that lunch moved.")
    func propose(_ id:String,_ commands:[Object],_ send:Object?) async throws -> Int {
        let frame = "f_\(t.line.frames)"
        w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:w.screen))
        var cards = 0, packet:Object = ["frame_id":frame,"commands":commands,"effect":send == nil ? "none" : "external"]
        packet["send"] = send
        t.decide = t.loop.reviewHandler(bridge:w.bridge,denyRisky:false) { [unowned t] _ in
            cards += 1
            t.clock.advance(.seconds(t.loop.reviewSeconds)); t.loop.reviewSource = "countdown"
            return true
        }
        try await t.plain(id,arguments:String(decoding:JSONSerialization.data(withJSONObject:packet),as:UTF8.self))
        try await t.look("after-"+id)
        return cards
    }
    for (i,person) in ["Robin","Kim","Lee"].enumerated() {
        w.box.to = person; w.box.body = "Lunch moved, \(person)."
        #expect(try await propose("to\(i)",[["do":"click","x":60,"y":30]],["kind":"message","authority":"ordinary","recipient":person,"body":w.box.body]) == 1)
        #expect(w.box.posts.count == i + 1)
    }
    w.box.typed = ""
    #expect(try await propose("type",[["do":"click","x":20,"y":70],["do":"type","text":"see you"]],nil) == 0)
    #expect(w.box.typed == "see you")
    await t.finish()
}
