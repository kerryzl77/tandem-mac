import Foundation
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// What must work on the FIRST proposal. The harness and the meaning of "first" are in OwnerPolicyBench.swift.

// ---- The live morning of December 31, in one session
@MainActor @Test(arguments:[false,true],[false,true])
func theLiveMorningAsOneJourney(sendKey: Bool,repaints: Bool) async throws {
    // Muse and Claude showed no draft to Accessibility. The second round is an app that does.
    for readable in [false,true] {
    let b = PolicyBench(), w = b.world, t = b.t, area = "journey"
    let tag = [sendKey ? "keyboard" : "click",readable ? "readable" : "unreadable",repaints ? "picture changed" : "same picture"].joined(separator:", ")
    w.readable = readable
    try await b.start("Tell Robin we meet at noon")
    var good = [Bool]()
    try await b.look()
    w.repainted = repaints; w.exposed = !repaints
    good.append(try await b.step(area,"Muse type, \(tag)",[PolicyBench.click(.field),["do":"type","text":"We meet at noon"]]) { w.body == "We meet at noon" })
    try await b.look()
    good.append(try await b.first(area,"Muse send, \(tag)"))
    try await b.look(); try await b.reply("Sent.")
    // The next message goes by shortcut. The countdown ends, and the user clicks while Return is down.
    try await b.ask(" Tell them to bring the notes."); try await b.look()
    w.body = "Bring the notes"
    w.onReturn = { b.clickElsewhere() }
    let before = b.posts
    #expect(try await b.send(key:true))
    #expect(b.posts == before+1 && b.panel.cards.last?.seconds == 5)
    await b.pass(4000)                                          // Hands off. The app looks again.
    try await b.look(); try await b.reply("I pressed Return. I cannot confirm it.")
    try await b.renew(.renewal)
    await b.pass(500)
    try await b.ask(" Open Claude and ask it for a summary."); try await b.look()
    good.append(try await b.step(area,"open Claude, \(tag)",[["do":"open_app","name":"Claude"]]) { w.place.app == "Claude" })
    try await b.look()
    good.append(try await b.step(area,"Claude click, \(tag)",[PolicyBench.click(.field)]) { w.touched.last == .field })
    try await b.look()
    good.append(try await b.step(area,"Claude type, \(tag)",[PolicyBench.click(.field),["do":"type","text":"Summarize this"]]) { w.body.contains("Summarize this") })
    try await b.look()
    good.append(try await b.first(area,"Claude send, \(tag)",key:sendKey))
    #expect(w.posts.last == ["Claude","Claude","Summarize this"])
    #expect(!good.contains(false),"\(good)")
    #expect(b.app.busy && t.loop.stopControl == nil)
    await b.end()
    }
}

// ---- A changed picture, the same receiver
@MainActor @Test(arguments:["named click","field click","click and type","type","key","opaque click","second click","two clicks and a wait"],["before","refresh"])
func aChangedPictureNeverHoldsAnOrdinaryStep(action: String,moment: String) async throws {
    for exposed in [true,false] {
        let b = PolicyBench(), w = b.world
        try await b.start(); try await b.look()
        w.exposed = exposed
        if action == "second click" { try await b.act([PolicyBench.click(.other)]); try await b.look() }
        if action == "two clicks and a wait" && !exposed { await b.end(); continue }         // Needs two visible buttons.
        if moment == "before" { w.repainted = true } else { b.onRefresh = { w.repainted = true } }
        let commands: [Object] = switch action {
        case "named click","second click": [PolicyBench.click(.other)]
        case "two clicks and a wait": [PolicyBench.click(.other),PolicyBench.click(.more),["do":"wait","ms":100]]
        case "field click": [PolicyBench.click(.field)]
        case "click and type": [PolicyBench.click(.field),["do":"type","text":"connect"]]
        case "type": [["do":"type","text":"connect"]]
        case "key": [["do":"key","chord":"down"]]
        default: [PolicyBench.click(.canvas)]
        }
        let clicks = w.touched.count
        #expect(try await b.step("pixels","\(action), \(moment), \(exposed ? "named" : "unnamed") controls",commands) {
            switch action { case "click and type","type": w.body == "connect"; case "key": w.keys == [125]; case "two clicks and a wait": w.touched == [.other,.more]; default: w.touched.count == clicks+1 }
        })
        #expect(b.posts == 0)
        await b.end()
    }
}

@MainActor @Test(arguments:["before the card","during the card","at the refresh","at the press"],[false,true])
func aChangedPictureNeverHoldsASend(moment: String,key: Bool) async throws {
    for exposed in [true,false] {
        let b = PolicyBench(), w = b.world
        try await b.start(); try await b.look()
        w.exposed = exposed; w.body = "Hello"
        switch moment {
        case "before the card": w.repainted = true
        case "during the card": Task { @MainActor in while !b.app.decision.pending { await Task.yield() }; w.repainted = true }
        case "at the refresh": b.onRefresh = { w.repainted = true }
        default: w.onMove = { w.repainted = true }
        }
        #expect(try await b.first("pixels","send by \(key ? "key" : "click"), \(moment), \(exposed ? "named" : "unnamed") controls",key:key))
        #expect(w.posts == [["Muse","Robin","Hello"]])
        await b.end()
    }
}

// ---- A fresh send after the user stopped one
@MainActor @Test(arguments:PolicyBench.Stop.allCases,["by voice","typed","after a minute","in another app"])
func aFreshSendAfterAStop(stop: PolicyBench.Stop,later: String) async throws {
    for key in [false,true] {
        let b = PolicyBench(), w = b.world
        try await b.start(); try await b.look()
        w.body = "Hello"
        #expect(try await b.send(key:key) { await b.pass(1300); try await b.stop(stop) })
        if stop == .sound { w.posts = [] }              // Noise is no stop. Either way the next send must work.
        #expect(b.posts == 0 && b.cards == 1,"the stop did not hold")
        await b.pass(later == "after a minute" ? 60_000 : 6500)
        try? await b.reply("Stopped.")
        #expect(b.app.busy,"the stop ended the session")
        if later == "in another app" { w.place = PolicyWorld.claude; w.body = "Hello Claude" }
        try await b.ask(later == "in another app" ? " Ask Claude instead." : " Send it now.",typed:later == "typed")
        try await b.look()
        #expect(try await b.first("after a stop","\(stop.rawValue), then \(later), \(key ? "key" : "click")",key:key))
        await b.end()
    }
}

// "Stop. Send it now." in one breath, while the card is open. The words end nothing by themselves. The model hears
// them, calls stop and proposes again, in the same response or in a later one.
@MainActor @Test(arguments:["en","zh","es"],["whole","split","words","letters","sound first","slow"])
func stopAndSendInOneBreath(language: String,shape: String) async throws {
    let (halt,go) = ["en":(" Stop."," Send it now."),"zh":("停。","现在发送。"),"es":(" Para."," Envíalo ahora.")][language]!
    func pieces(_ text: String) -> [String] {
        switch shape {
        case "letters": return text.reduce(into:[String]()) { all,c in all.last == " " ? all[all.count-1].append(c) : all.append(String(c)) }
        case "words" where language != "zh": return text.split(separator:" ").map { " " + $0 }
        case "words": return stride(from:0,to:text.count,by:2).map { String(Array(text)[$0..<min($0+2,text.count)]) }
        default: return [text]
        }
    }
    for flow in ["same response","later response"] {
        let b = PolicyBench(), w = b.world, key = flow == "later response"
        try await b.start(); try await b.look()
        w.body = "Hello"
        let opened = try await b.send(key:key) {
            await b.pass(1300)
            if shape == "sound first" { try await b.sound("started"); await b.pass(300) }
            for piece in shape == "whole" ? [halt+go] : pieces(halt) { try await b.t.say(piece) }
            if shape == "slow" { await b.pass(1200) }
            if shape != "whole" { for piece in pieces(go) { try await b.t.say(piece); if shape == "words" { await b.pass(200) } } }
            #expect(b.app.decision.pending && b.posts == 0,"the words alone ended the card")
            if key { try await b.modelStop() }
            else { b.t.delegate("both"); b.t.created("both"); try await b.modelStop(in:"both") }
        }
        #expect(opened && b.posts == 0 && b.cards == 1,"the model's stop did not hold")
        if key { await b.pass(300); try await b.look() }
        #expect(try await b.first("one breath","\(language), \(shape), \(flow)",key:key) { try await b.send(key:key,response:key ? nil : "both") })
        if !key { b.t.line.emit(["type":"response.completed","response":["id":"both"]]); try await b.t.drain() }

        await b.end()
    }
}

// The model has the user's stop and decides to propose again. That is a fresh card, never a send.
@MainActor @Test(arguments:PolicyBench.Stop.allCases)
func theModelMayProposeAgainAfterAStop(stop: PolicyBench.Stop) async throws {
    let b = PolicyBench()
    try await b.start(); try await b.look()
    b.world.body = "Hello"
    #expect(try await b.send(key:false) { await b.pass(1300); try await b.stop(stop,words:[" Hold on, is that Robin? Yes, fine."]) })
    if stop == .sound { b.world.posts = [] }
    #expect(b.posts == 0)
    await b.pass(6500); try await b.look()
    #expect(try await b.first("proposed again, no new request",stop.rawValue))
    await b.end()
}

// ---- Drafts, apps and connections
@MainActor @Test(arguments:["nothing","stopped","interrupted"],PolicyBench.Break.allCases)
func aFreshSendWhereverItIs(earlier: String,how: PolicyBench.Break) async throws {
    for place in ["same app","another app","another app, forward after the picture"] {
        for readable in [true,false] { for key in [false,true] {
            let b = PolicyBench(), w = b.world
            try await b.start(); try await b.look()
            w.readable = readable; w.body = "Hello"
            switch earlier {
            case "stopped": #expect(try await b.send(key:key,during:{ await b.pass(1300); try await b.stop(.voice) })); #expect(b.posts == 0); await b.pass(6500)
            case "interrupted":
                // The countdown approves the press and the user clicks during it. Nobody knows whether it arrived.
                let click = { b.clickElsewhere() }
                if key { w.onReturn = click } else { w.onMove = click }
                try await b.send(key:key); await b.pass(5000)
            default: break
            }
            try? await b.reply("Okay.")
            try await b.renew(how)
            await b.pass(500)
            if place == "another app" { w.place = PolicyWorld.claude; w.body = "Hello Claude" }
            try await b.ask(place == "another app" ? " Ask Claude too." : " Send it now."); try await b.look()
            if place.hasSuffix("picture") { b.record(b.t.line.frames); w.place = PolicyWorld.claude; w.body = "Hello Claude" }
            #expect(try await b.first("drafts","after \(earlier), \(how.rawValue), \(place), \(readable ? "readable" : "unreadable"), \(key ? "key" : "click")",key:key) {
                try await b.send(key:key,frame:place.hasSuffix("picture") ? b.t.line.frames : nil)
            })
            await b.end()
        } }
    }
}

// The app dies under the result of a send in Muse. The next request is for Claude, or for the same message again.
@MainActor @Test(arguments:["same app","another app"],[true,false])
func aFreshSendAfterALostResult(place: String,readable: Bool) async throws {
    for key in [false,true] {
        let b = PolicyBench(), w = b.world
        try await b.start(); try await b.look()
        w.readable = readable; w.body = "Hello"
        b.loseResult = true
        try await b.send(key:key)
        #expect(b.posts == 1)
        try await b.reconnected(1)
        await b.pass(500)
        if place == "another app" { w.place = PolicyWorld.claude; w.body = "Hello Claude" }
        try await b.ask(place == "another app" ? " Ask Claude too." : " Send it again."); try await b.look()
        #expect(try await b.first("lost result","\(place), \(readable ? "readable" : "unreadable"), \(key ? "key" : "click")",key:key))
        #expect(b.posts == 2)
        await b.end()
    }
}

// Two requests for the same words are two messages.
@MainActor @Test(arguments:[false,true])
func askingAgainSendsAgain(key: Bool) async throws {
    let b = PolicyBench()
    try await b.start(); try await b.look()
    b.world.body = "Hello"
    #expect(try await b.first("asked again","first request",key:key))
    try await b.look(); try await b.reply("Sent.")
    try await b.ask(" Send the same thing once more."); try await b.look()
    #expect(try await b.first("asked again","second request",key:key))
    await b.end()
}
