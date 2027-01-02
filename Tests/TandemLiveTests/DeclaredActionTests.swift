import CoreVideo
import Foundation
import Testing
@testable import TandemCapture
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// The model declares what an act does. Without that a shortcut or a name opens no card, except the name of the very
// button that a click presses, if it says Send, Reply or the like (SPEC 1.12).

private let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)

@MainActor private final class Pressed: EventPoster {
    var log = [String]()
    func post(_ e:OSEvent) {
        if e.kind == .mouseDown { log.append("click") }
        if e.kind == .keyDown, !Keys.isModifier(e.key ?? "") { log.append(e.key ?? "") }
    }
}

// One act, from the model's call through the product's review to the posted events.
@MainActor private func declare(_ effect:String, _ commands:[Object], label:String, role:String = "AXButton", nearby:String? = nil,
                                answer:Bool? = nil) async throws
    -> (posted:[String], cards:[Bool], results:[String]) {
    let sink = Pressed(), t = Talk(poster:sink)
    defer { t.loop.stop() }
    t.loop.describeConfirmation = true
    let bridge = ToolBridge(executor:t.reviewExecutor,layout:{[screen]},front:{1},appName:{"Workspace"},
        targetAt:{ point in ClickTarget(app:"Workspace",window:"Workspace",role:role,
                                        label:point.x > 50 ? nearby ?? label : label,windowID:5) },
        messageField:{_ in false},focus:{(role,label,"Workspace")},draft:{nil})
    var cards = [Bool]()
    t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned t] _ in
        cards.append(t.loop.timedReview)
        t.clock.advance(.seconds(t.loop.timedReview ? 5 : 600))
        // Silence: the timer runs a declared send. A payment or a deletion gets no Yes from it.
        t.loop.reviewSource = answer != nil ? "button" : t.loop.timedReview ? "countdown" : "timeout"
        return answer ?? t.loop.timedReview
    }
    t.dispatch = { act,approved in await bridge.run(act,confirmed:approved) }
    try await t.start()
    t.line.legacyActions = false
    try await t.say("Use the selected control")
    t.delegate("task")
    try await t.look("inspect")
    let id = "f_\(t.line.frames)"
    bridge.record(id:id,mapping:Mapping(shotW:100,shotH:100,display:screen))
    let call:Object = ["frame_id":id,"effect":effect,"commands":commands]
    try await t.plain("act",arguments:String(decoding:try JSONSerialization.data(withJSONObject:call),as:UTF8.self))
    let rows = t.line.rows.last { $0["results"] != nil }?["results"] as? [Object] ?? []
    await t.finish()
    return (sink.log,cards,rows.map { $0["status"] as? String ?? "" })
}
@MainActor private let press:Object = ["do":"click","x":20,"y":40]
@MainActor private func key(_ chord:String) -> Object { ["do":"key","chord":chord] }

@MainActor @Test(arguments:["View post history","Reply settings","Delete filter","发布记录"],["click","return, then click","space"])
func aDeclaredLocalPressRunsDirectly(label:String,shape:String) async throws {
    let commands = shape == "click" ? [press] : shape == "space" ? [key("space")] : [key("return"),press]
    let all = shape == "click" ? ["click"] : shape == "space" ? ["space"] : ["return","click"]
    for role in ["AXMenuItem","AXLink","AXGroup"] {
        let seen = try await declare("none",commands,label:label,role:role)
        #expect(seen.cards.isEmpty && seen.posted == all,"\(role)")
        #expect(seen.results == Array(repeating:"succeeded",count:commands.count),"\(role)")
    }
    // On a button of that name the click counts as a send for now: one card of five seconds, one press. The keys
    // never do, and neither does a name without a listed word.
    let seen = try await declare("none",commands,label:label), counted = shape != "space"
    #expect(seen.cards == (counted ? [true] : []) && seen.posted == (counted ? [all[0]] : all))
    #expect(seen.results == ["succeeded"] + (commands.count == 1 ? [] : [counted ? "skipped" : "succeeded"]))
    let plain = try await declare("none",commands,label:"Archive")
    #expect(plain.cards.isEmpty && plain.posted == all)
    // Stop under the card: nothing goes out.
    if counted {
        let stopped = try await declare("none",commands,label:label,answer:false)
        #expect(stopped.cards == [true] && stopped.posted.isEmpty)
    }
}

// The words of SPEC 1.12. This is a copy of its own: a change in the product turns
// the tests red.
private let listed = ["send","delete","pay","purchase","submit","steer","queue","post","publish","reply","comment",
                      "发送","删除","支付","发布","回复","评论"]

// A click on a button with such a word, declared none: one card of five seconds, one press. The same word on a
// field, a link or a menu item, on the window, or on the button that Return presses opens none.
@MainActor @Test(arguments:listed)
func everyListedWordOpensOneCardOnItsButton(word:String) async throws {
    for label in [word,word.capitalized,word.first!.isASCII ? "Go and \(word) it" : "请" + word] {
        let click = try await declare("none",[press],label:label)
        #expect(click.cards == [true] && click.posted == ["click"] && click.results == ["succeeded"],"\(label)")
        if label != word { continue }       // The rest once for each word.
        let stopped = try await declare("none",[press],label:label,answer:false)
        #expect(stopped.cards == [true] && stopped.posted.isEmpty,"\(label)")
        for role in ["AXTextArea","AXTextField","AXLink","AXMenuItem"] {
            let other = try await declare("none",[press],label:label,role:role)
            #expect(other.cards.isEmpty && other.posted == ["click"],"\(label) \(role)")
        }
        // A field of that name, or the button itself, has the keyboard.
        for role in ["AXTextArea","AXButton"] {
            let key = try await declare("none",[key("return")],label:label,role:role)
            #expect(key.cards.isEmpty && key.posted == ["return"] && key.results == ["succeeded"],"\(label) \(role)")
            let line = try await declare("none",[["do":"type","text":"a\n"]],label:label,role:role)
            #expect(line.cards.isEmpty && line.results == ["succeeded"],"\(label) \(role)")
        }
        // The click goes to an unlisted button beside it.
        let beside = try await declare("none",[press],label:"Archive",nearby:label)
        #expect(beside.cards.isEmpty && beside.posted == ["click"],"\(label)")
        let far = try await declare("none",[["do":"click","x":70,"y":40]],label:"Archive",nearby:label)
        #expect(far.cards == [true] && far.posted == ["click"],"\(label)")
    }
}

@MainActor @Test(arguments:["Archive","Sender","Payment","Posture","Undeleted","Replying","Open","存档",""])
func aButtonWithoutAListedWordOpensNoCard(label:String) async throws {
    let click = try await declare("none",[press],label:label)
    #expect(click.cards.isEmpty && click.posted == ["click"] && click.results == ["succeeded"])
}

// Declared a payment or a deletion, the same button asks Yes or No. No timer runs it.
@MainActor @Test(arguments:["Delete","Pay","Purchase","删除","支付"],["deletion","payment"])
func aDeclaredPaymentOrDeletionNeverTakesTheTimer(label:String,effect:String) async throws {
    let silent = try await declare(effect,[press],label:label)
    #expect(silent.cards == [false] && silent.posted.isEmpty)
    let no = try await declare(effect,[press],label:label,answer:false)
    #expect(no.cards == [false] && no.posted.isEmpty)
    let yes = try await declare(effect,[press],label:label,answer:true)
    #expect(yes.cards == [false] && yes.posted == ["click"])
}

@MainActor @Test(arguments:["external","deletion","payment"],["silence","yes","no"])
func aDeclaredEffectKeepsItsCard(effect:String,answer:String) async throws {
    // The label says nothing either way.
    for label in [["external":"Send","deletion":"Delete","payment":"Pay"][effect]!,"More"] {
        let seen = try await declare(effect,[press],label:label,answer:answer == "silence" ? nil : answer == "yes")
        #expect(seen.cards == [effect == "external"])
        #expect(seen.posted == (answer == "yes" || (answer == "silence" && effect == "external") ? ["click"] : []))
    }
}

private let shortcuts = ["cmd+return","rightcmd+enter","cmd+delete","cmd+forwarddelete","cmd+w","cmd+q"]
@MainActor @Test(arguments:shortcuts,["alone","after a click","before a click"])
func aDeclaredLocalShortcutRunsDirectly(chord:String,place:String) async throws {
    let last = try #require(Keys.parseCombo(chord)?.last)
    let commands = place == "alone" ? [key(chord)] : place == "after a click" ? [press,key(chord)] : [key(chord),press]
    let seen = try await declare("none",commands,label:"Cell 4")
    #expect(seen.cards.isEmpty)
    #expect(seen.posted == (place == "alone" ? [last] : place == "after a click" ? ["click",last] : [last,"click"]))
    #expect(seen.results == Array(repeating:"succeeded",count:commands.count))
}

@MainActor @Test(arguments:shortcuts,["external","deletion"])
func aDeclaredShortcutKeepsItsCard(chord:String,effect:String) async throws {
    let last = try #require(Keys.parseCombo(chord)?.last)
    let silent = try await declare(effect,[key(chord)],label:"Cell 4")
    #expect(silent.cards == [effect == "external"])
    #expect(silent.posted == (effect == "external" ? [last] : []))
    let yes = try await declare(effect,[key(chord)],label:"Cell 4",answer:true)
    #expect(yes.cards == [effect == "external"] && yes.posted == [last])
}

@MainActor private final class Typed: EventPoster {
    var typed = "", clicked:(() -> Void)?
    func post(_ e:OSEvent) {
        if e.kind == .keyDown { typed += e.text ?? "" }
        if e.kind == .mouseUp { clicked?() }
    }
}

// A space or a line break typed as a key presses the focused button, as the keys themselves do.
// Only a macOS security dialog or a password field refuses it. Nothing in the words is compared.
@MainActor @Test(arguments:["security","button","field"],["a b"," ","one\ntwo","word"])
func typedTextNeverPressesASecurityButton(receiver:String,text:String) async throws {
    for moved in [false,true] {
        // Moved: the click before the text brings the receiver into focus.
        var focused = !moved
        let page = Typed(), input = TandemInput.Executor(testSink:page)
        page.clicked = { focused = true }
        let bridge = ToolBridge(executor:input,layout:{[screen]},front:{1},messageField:{_ in false},
            focus:{ (receiver == "field" ? "AXTextField" : "AXButton","","Panel") },draft:{nil})
        bridge.readActivation = { point,_ in .init(protected:point == nil && focused && receiver == "security") }
        bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
        let commands:[Command?] = (moved ? [.click(x:20,y:20,button:.left,count:1)] : []) + [.type(text)]
        let act = Act(frameID:"f",commands:commands), result = await bridge.run(act)
        guard receiver == "security", text != "word" else {
            #expect(result.results == Array(repeating:.ok,count:commands.count) && page.typed == text)
            continue
        }
        if moved {
            // The click ran. Input stops at the character that would press.
            #expect(result.results == [.ok,.failed])
            #expect(page.typed == String(text.prefix { $0 != " " && $0 != "\n" }))
            #expect(result.note?.contains("macOS security approval belongs to the user") == true)
        } else {
            #expect(result.results == [.confirm] && page.typed.isEmpty)
            #expect(await bridge.review(act,inspectMessage:true) { _,_ in true } == .invalidated(.authority))
            #expect(await bridge.run(act,confirmed:true).results == [.stale] && page.typed.isEmpty)
        }
    }
}
