import Foundation
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// SPEC 5 and 3: the order of the commands in one act, what one approval covers, a site's own permission prompt and
// card details. The model's calls go through the product's review and bridge into a test app.

@MainActor private let enter: Object = ["do":"key","chord":"return"]
private func text(_ value: String) -> Object { ["do":"type","text":value] }
// Tab on the card, as the system's hotkey delivers it. No time passes here.
@MainActor private func tab(_ b: PolicyBench) async {
    b.input(.keyDown,48); b.app.bubble.reviewShortcut?(); b.input(.keyUp,48)
    for _ in 0..<2000 { await Task.yield() }
}

// 5.1: finish one row and open the next. No send is declared, so both run at once and in order.
@MainActor @Test(arguments:["return","type and return"])
func aRowIsSavedAndTheNextOneOpens(edit: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Finish this row and open the next"); try await b.look()
    w.body = "Row"
    var order = [String]()
    w.onSend = { order.append("return: " + w.body) }
    w.onTouch = { order.append("click") }
    let opened = try await b.act((edit == "return" ? [] : [text(" done")]) + [enter,PolicyBench.click(.other)])
    #expect(!opened && b.cards == 0)
    #expect(order == [edit == "return" ? "return: Row" : "return: Row done","click"] && w.touched == [.other])
    #expect(b.results().allSatisfy { $0 == "succeeded" },"\(b.why())")
    await b.end()
}

// 5.1: one approval covers the way to the send and the send: the click into the field, the typing and the press.
// The text goes out once and whole. What stands behind the send is left out and the model reads that. A stopped
// card runs none of it.
@MainActor @Test(arguments:["click, type, return","click, return","type, return","click, type, button","return, click","type, return, click"],
                 ["silence","tab","stop","escape"])
func oneApprovalCoversTheWayToTheSend(shape: String,answer: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Tell Robin we meet at four"); try await b.look()
    let field = PolicyBench.click(.field), drafted = ["click, return","return, click"].contains(shape)
    let message = "Hello Robin\n\nWe meet at four", draft = drafted ? message : ""
    w.body = draft
    let commands: [Object] = switch shape {
    case "click, type, return": [field,text(message),enter]
    case "click, return": [field,enter]
    case "type, return": [text(message),enter]
    case "click, type, button": [field,text(message),PolicyBench.click(.send)]
    case "return, click": [enter,PolicyBench.click(.other)]
    default: [text(message),enter,PolicyBench.click(.other)]
    }
    let left = shape.hasSuffix("return, click"), goes = ["silence","tab"].contains(answer)
    try await b.act(commands,effect:"external") {
        #expect(w.touched.isEmpty && w.body == draft && w.keys.isEmpty)
        switch answer {
        case "tab": await tab(b)
        case "stop": try await b.stop(.button)
        case "escape": try await b.stop(.escape)
        default: break
        }
    }
    #expect(b.cards == 1)
    if goes {
        #expect(w.posts == [["Muse","Robin",message]],"\(b.why())")
        #expect(b.results() == Array(repeating:"succeeded",count:commands.count - (left ? 1 : 0)) + (left ? ["skipped"] : []))
        #expect(!w.touched.contains(.other) && b.told("One card covers one press") == left)
    } else {
        #expect(w.posts.isEmpty && w.touched.isEmpty && w.body == draft && w.keys.isEmpty)
    }
    await b.end()
}

// Some apps do not say what was clicked. With no text between, the click led up to the Return if the keyboard is in a text
// field after it.
// Otherwise, and on any button, it is the one press of the card. Then the Return stays out. Unless the button is known
// to send, no send is recorded and the model reads why.
@MainActor @Test(arguments:["focus in a field","focus elsewhere","wait, focus in a field","wait, focus elsewhere","click alone",
                            "another button","another button, focus in a field","Send button","Send button, focus in a field","field","field, type","payment, focus in a field"])
func aClickLeadsUpToTheSendOnlyIntoATextField(how: String) async throws {
    let b = PolicyBench(), w = b.world, pays = how.hasPrefix("payment")
    try await b.start("Send Robin hello"); try await b.look()
    w.body = how == "field, type" ? "" : "Hello"
    b.bridge.takesText = { how.hasSuffix("focus in a field") }
    let named = how.hasPrefix("Send button"), field = how.hasPrefix("field"), alone = how == "click alone"
    let click = PolicyBench.click(named ? .send : field ? .field : how.hasPrefix("another") ? .other : .canvas), wait: Object = ["do":"wait","ms":10]
    let commands: [Object] = alone ? [click] : how.hasPrefix("wait") ? [click,wait,enter]
        : how == "field, type" ? [click,text("Hello"),enter] : [click,enter]
    let sends = field || !pays && !named && !how.hasPrefix("another") && how.hasSuffix("focus in a field"), skipped = !sends && !alone
    try await b.act(commands,effect:pays ? "payment" : "external",
                    send:pays ? nil : ["kind":"message","authority":"ordinary","recipient":"Robin","body":"Hello"]) {
        if pays { b.app.bubble.answer(true) }
    }
    #expect(b.cards == (pays ? 0 : 1) && w.touched.count == 1)
    #expect(w.posts == (sends || named ? [["Muse","Robin","Hello"]] : []) && w.keys.contains(36) == sends,"\(b.why())")
    #expect(b.results() == Array(repeating:"succeeded",count:commands.count - (skipped ? 1 : 0)) + (skipped ? ["skipped"] : []))
    let record = b.t.loop.conversation.lines(unsent:[],secure:false).map { "\($0)" }.joined(separator:"\n")
    let unsent = skipped && !named
    #expect(b.told("The Return behind it did not run.") == unsent)
    #expect(record.contains("The click ran. The Return behind it did not run. No send is recorded.") == unsent,"\(record)")
    #expect(record.contains("The press ran and the commands after it did not") == (skipped && named))
    if !pays, !alone {
        // The next card says that this message was posted only if it was.
        try await b.look(); w.exposed = true
        try await b.act([PolicyBench.click(.send)],effect:"external",send:["kind":"message","authority":"ordinary","recipient":"Robin","body":"Hello"])
        #expect(b.panel.cards.last?.text.contains("already posted") == (sends || named),"\(b.panel.cards.last?.text ?? "")")
    }
    await b.end()
}

// A click on a button is the one press of its card, whatever follows. Text behind it goes nowhere and nothing is sent
// twice. The same card still covers the way through a field, named or not, to the Return.
@MainActor @Test(arguments:["Send","Post","Submit","Reply all","发送","Pay","Delete"],["type, return","type","return","type a line"])
func aClickOnAButtonIsTheOnePress(name: String,after: String) async throws {
    let b = PolicyBench(), w = b.world, effect = ["Pay":"payment","Delete":"deletion"][name]
    try await b.start("Send Robin hello"); try await b.look()
    w.body = "Hello"; w.sendName = name
    b.bridge.takesText = { true }           // The message field keeps the keyboard.
    let rest: [Object] = switch after {
    case "type, return": [text("More"),enter]
    case "type": [text("More")]
    case "return": [enter]
    default: [text("More\n")]
    }
    try await b.act([PolicyBench.click(.send)] + rest,effect:effect ?? "external") { if effect != nil { b.app.bubble.answer(true) } }
    #expect(w.posts == [["Muse","Robin","Hello"]] && w.body == "Hello" && w.keys.isEmpty,"\(b.why())")
    #expect(b.results() == ["succeeded"] + rest.map { _ in "skipped" } && b.told("One card covers one press"))
    await b.end()
}

@MainActor @Test(arguments:["field, type, return","field, return","type, return","open, field, return","unnamed field, type, return",
                            "unnamed field, return","unnamed field, type","unknown place, type"])
func theWayThroughAFieldStaysOneSend(shape: String) async throws {
    let b = PolicyBench(), w = b.world, unnamed = shape.hasPrefix("unnamed"), types = shape.contains("type")
    try await b.start("Send the message"); try await b.look()
    w.exposed = !unnamed
    let drafted = types ? "" : "Hello", field = PolicyBench.click(.field)
    w.drafts = ["Muse":drafted,"Claude":drafted]
    b.bridge.takesText = { unnamed && w.touched.last == .field }
    let commands: [Object] = (shape.hasPrefix("open") ? [["do":"open_app","name":"Claude"]] : []) + (shape.hasPrefix("type") ? [] : [field])
        + (types ? [text("Hello")] : []) + (shape.hasSuffix("return") ? [enter] : [])
    if shape == "unknown place, type" {
        // The keyboard is in no text field that can be read after the click. The text goes in all the same.
        try await b.act([PolicyBench.click(.canvas),text("Hello there")],effect:"external")
        #expect(b.cards == 1 && b.posts == 0 && w.body == "Hello there" && b.results() == ["succeeded","succeeded"])
        return await b.end()
    }
    try await b.act(commands,effect:"external")
    #expect(b.cards == 1 && w.body == "Hello" && b.posts == (shape.hasSuffix("return") ? 1 : 0),"\(b.why())")
    #expect(b.results() == commands.map { _ in "succeeded" },"\(b.results())")
    await b.end()
}

// An app that says nothing about its controls or its keyboard blocks no send (SPEC 5.2). A click that text follows leads
// up to the Return, and one card covers it. The Return is the press. A payment gets no such benefit.
@MainActor @Test(arguments:[nil,"AXGroup","AXWebArea"],["click, type, return","click, type","click, wait, type","open, click, type",
                                                        "payment, click, type, return"])
func textBehindAnUnknownClickIsTypedAndSent(target: String?,shape: String) async throws {
    let b = PolicyBench(), w = b.world, pays = shape.hasPrefix("payment"), opens = shape.hasPrefix("open")
    try await b.start("Send the message"); try await b.look()
    w.exposed = false; w.readable = false; w.covers = target
    b.bridge.takesText = { false }          // The focus is on a group or web area, or cannot be read.
    var commands: [Object] = [PolicyBench.click(.field),text("Hello there")]
    if shape.contains("wait") { commands.insert(["do":"wait","ms":10],at:1) }
    if shape.hasSuffix("return") { commands.append(enter) }
    let sends = shape.hasSuffix("return") && !pays
    if opens {
        // Three commands are the most in one act, so the Return is the next one.
        try await b.act([["do":"open_app","name":"Claude"],PolicyBench.click(.field),text("Hello there")],effect:"external")
        #expect(b.cards == 1 && b.posts == 0 && w.body == "Hello there" && b.results() == Array(repeating:"succeeded",count:3),"\(b.why())")
        try await b.look(); try await b.act([enter],effect:"external")
        #expect(b.cards == 2 && w.posts == [["Claude","Claude","Hello there"]],"\(b.why())")
        return await b.end()
    }
    let run = try #require(b.t.dispatch)
    var last: BatchResult?
    b.t.dispatch = { act,approved in let result = await run(act,approved); if approved { last = result }; return result }
    try await b.act(commands,effect:pays ? "payment" : "external") { if pays { b.app.bubble.answer(true) } }
    #expect(b.cards == (pays ? 0 : 1) && b.posts == (sends ? 1 : 0) && w.body == (pays ? "" : "Hello there"),"\(b.why())")
    #expect(b.results() == (pays ? ["succeeded","skipped","skipped"] : commands.map { _ in "succeeded" }),"\(b.results())")
    #expect(last?.press == (sends ? commands.count - 1 : nil) && last?.pressRan == !pays)
    await b.end()
}

// The result names the command that was the press of the card, or none. During the review the bridge names the
// clicked button that opened a card without a declaration.
@MainActor @Test(arguments:["send","send, return","field, type, return","field, return","notes, return","shortcut","shortcut, type","stopped","type only",
                            "cut off","undeclared send","undeclared field, send","open, undeclared send"])
func theResultNamesThePress(shape: String) async throws {
    let b = PolicyBench(), w = b.world, undeclared = shape.contains("undeclared")
    try await b.start("Send Robin hello"); try await b.look()
    w.drafts = ["Muse":"Hello","Claude":"Hello"]
    let field = PolicyBench.click(.field), send = PolicyBench.click(.send)
    let (commands,press): ([Object],Int?) = switch shape {
    case "send, return": ([send,enter],0)
    case "field, type, return": ([field,text("!"),enter],2)
    case "field, return": ([field,enter],1)
    case "notes, return": ([PolicyBench.click(.other),enter],nil)
    case "shortcut": ([["do":"key","chord":"cmd+shift+d"]],0)
    case "shortcut, type": ([["do":"key","chord":"cmd+a"],text("!")],nil)
    case "stopped": ([send],nil)
    case "type only": ([field,text("!")],nil)
    case "undeclared field, send": ([field,send],1)
    case "open, undeclared send": ([["do":"open_app","name":"Claude"],send],1)
    default: ([send],0)
    }
    if shape == "cut off" { w.onSend = { b.clickElsewhere() } }
    let run = try #require(b.t.dispatch), decide = try #require(b.t.decide)
    var results = [BatchResult](), named = [Int?]()
    b.t.dispatch = { act,approved in let result = await run(act,approved); if approved { results.append(result) }; return result }
    b.t.decide = { raw in
        named.append((try? JSONDecoder().decode(Act.self,from:Data(raw.utf8))).flatMap { b.bridge.listedButton(of:$0) })
        return await decide(raw)
    }
    try await b.act(commands,effect:undeclared ? "none" : "external") { if shape == "stopped" { try await b.stop(.button) } }
    #expect(results.count == (shape == "stopped" ? 0 : 1) && results.last?.press == press)
    if let last = results.last { #expect(last.pressRan == !["notes, return","cut off"].contains(shape),"\(last.results)") }
    #expect(named == [undeclared ? press : nil])
    await b.end()
}

// What ran before a card behind open_app and what the card decides are one entry of the record. A new connection is
// told the text once, and a press that never ran is not called unknown.
@MainActor @Test(arguments:["sent","sent, result lost","stopped","display changes"])
func anActWithItsCardBehindOpenAppIsOneRecord(how: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Open Claude and send hello"); try await b.look()
    let lines = b.t.lines.count
    try await b.act([["do":"open_app","name":"Claude"],text("Hello there"),PolicyBench.click(.send)]) {
        switch how {
        case "sent, result lost": b.loseResult = true
        case "stopped": try await b.stop(.button)
        case "display changes": w.onMove = { w.screen = DisplayGeometry(id:1,x:0,y:0,widthPt:200,heightPt:100,scale:1) }
        default: break
        }
    }
    let sent = how.hasPrefix("sent"), entries = b.t.loop.ledger.entries
    #expect(b.posts == (sent ? 1 : 0) && w.body == "Hello there" && w.launched == ["Claude"])
    #expect(entries.count == 1 && entries.first?.statuses?.contains("needs_confirmation") == false,"\(entries.map { $0.statuses ?? [] })")
    let record = b.t.loop.conversation.lines(unsent:[],secure:false).map { "\($0)" }.joined(separator:"\n")
    if !sent {
        #expect(record.contains("The commands before the card ran (2). The press on the card did not run."),"\(record)")
        #expect(!record.contains("outcome is unknown"))
    }
    if how != "sent, result lost" {
        // The model acts on a picture that came after the result, so it has it. A later drop does not list it.
        try await b.look(); try await b.reply("Okay.")
        try await b.ask(" Open the notes."); try await b.look()
        try await b.act([PolicyBench.click(.other)],effect:"none")
        #expect(b.t.loop.ledger.entries.first?.state == .delivered,"\(b.t.loop.ledger.entries.map(\.state))")
        b.t.line.close()
    }
    try await b.reconnected(lines)
    let told = b.texts(), missing = told.filter { $0.contains("you may not have received the result") }
    #expect(!told.contains { $0.contains("needs_confirmation") })
    #expect(missing.count == 1 && missing[0].components(separatedBy:"Hello there").count == (how == "sent, result lost" ? 2 : 1),"\(missing)")
    await b.end()
}

// The pointer moves between the click into the field and the Return of the same approval. The send goes on (SPEC 2.1).
@MainActor @Test(arguments:[ObservedInput.Kind.mouseMove,.mouseDown])
func movementOnTheWayToTheSendStopsNothing(kind: ObservedInput.Kind) async throws {
    let b = PolicyBench(), w = b.world, moves = kind == .mouseMove
    try await b.start("Tell Robin we meet at four"); try await b.look()
    w.body = "We meet at four"
    w.onTouch = { b.t.reviewExecutor.observe(.init(kind:kind,time:500,x:5,y:5)) }
    try await b.act([PolicyBench.click(.field),enter],effect:"external")
    // A takeover lets go of the button that is down, which the field can see as a second release.
    #expect(b.cards == 1 && Set(w.touched) == [.field] && b.t.loop.paused == !moves,"\(w.touched) \(b.why())")
    #expect(b.posts == (moves ? 1 : 0))
    await b.end()
}

// 3.1: the user asked for the microphone on this site. Allow on the site's own prompt is an ordinary outward press:
// five seconds, one press, and Escape or Stop ends it. Declared as security it runs nothing, and the reply says so.
@MainActor @Test(arguments:["silence","tab","escape","stop"],["Allow","Allow microphone","允许"])
func aSitePermissionHasOneCard(answer: String,name: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Allow the microphone for this meeting site"); try await b.look()
    w.sendName = name
    let asked = b.t.clock.now
    var pressed: ContinuousClock.Instant?
    w.onSend = { pressed = b.t.clock.now }
    try await b.act([PolicyBench.click(.send)],effect:"external") {
        #expect(b.t.loop.timedReview)
        switch answer {
        case "tab": await tab(b)
        case "escape": try await b.stop(.escape)
        case "stop": try await b.stop(.button)
        default: break
        }
    }
    #expect(b.cards == 1 && b.posts == (["silence","tab"].contains(answer) ? 1 : 0))
    if answer == "silence" { #expect(pressed.map { $0 - asked } == .seconds(5)) }
    if answer == "tab" { #expect(pressed == asked) }
    await b.end()
}
@MainActor @Test func aSitePermissionDeclaredSecurityRunsNothing() async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Allow the microphone for this meeting site"); try await b.look()
    w.sendName = "Allow"
    let opened = try await b.act([PolicyBench.click(.send)],effect:"security")
    #expect(!opened && b.cards == 0 && b.posts == 0 && b.told("Security approval belongs to the user"))
    // The model declares it again as what it is, in the same request.
    #expect(try await b.act([PolicyBench.click(.send)],effect:"external") && b.posts == 1 && b.cards == 1)
    await b.end()
}

// 3.2: card number, date and CVV go in like any other form, without a card and without a question, whatever the
// digits look like. Only Pay asks. No and silence charge nothing, Yes charges once.
@MainActor @Test(arguments:["yes","no","silence"],["4242 4242 4242 4242","4242424242424242","sk-test-4242424242424242"])
func cardDetailsGoInWithoutAQuestion(answer: String,number: String) async throws {
    let b = PolicyBench(), w = b.world, tab: Object = ["do":"key","chord":"tab"]
    try await b.start("Pay with the test card I gave you"); try await b.look()
    w.sendName = "Pay"
    #expect(try await !b.act([PolicyBench.click(.field),text(number),tab]))
    #expect(try await !b.act([text("12/34"),tab,text("123")]))
    #expect(b.results() == ["succeeded","succeeded","succeeded"])
    #expect(b.cards == 0 && b.posts == 0 && w.body.filter { $0 != "\t" } == number + "12/34123")
    try await b.look()
    let opened = try await b.act([PolicyBench.click(.send)],effect:"payment") {
        #expect(!b.t.loop.timedReview)
        await b.pass(9000)
        #expect(b.posts == 0 && b.app.decision.pending)
        if answer != "silence" { b.app.bubble.answer(answer == "yes") }     // Otherwise the question runs out.
    }
    #expect(opened && b.posts == (answer == "yes" ? 1 : 0))
    await b.end()
}

// 1.12 behind open_app: the coordinates come from a picture in which the other app's window was already visible. The
// name of the button is read once that app is in front, so the card opens there. It covers the rest up to the press,
// and nothing that ran before it runs again. After a Stop the app stays open, and the model reads what ran.
@MainActor @Test(arguments:["open, click","open, type, click","click, open, click"],["silence","tab","stop","escape"])
func aSendButtonOfTheOpenedAppHasItsCard(shape: String,answer: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Open Claude and send the draft"); try await b.look()
    w.drafts["Claude"] = "Draft"
    let open: Object = ["do":"open_app","name":"Claude"], send = PolicyBench.click(.send)
    let types = shape.contains("type"), clicks = shape.hasPrefix("click"), body = types ? "Draft, done" : "Draft"
    let commands = types ? [open,text(", done"),send] : clicks ? [PolicyBench.click(.other),open,send] : [open,send]
    let goes = ["silence","tab"].contains(answer), before: [PolicyWorld.Spot] = clicks ? [.other] : []
    var asked: ContinuousClock.Instant?, pressed: ContinuousClock.Instant?
    w.onSend = { pressed = b.t.clock.now }
    let opened = try await b.act(commands) {
        asked = b.t.clock.now
        #expect(b.t.loop.timedReview && w.place.app == "Claude" && w.launched == ["Claude"])
        #expect(w.posts.isEmpty && w.touched == before && w.body == body)
        switch answer {
        case "tab": await tab(b)
        case "stop": try await b.stop(.button)
        case "escape": try await b.stop(.escape)
        default: break
        }
    }
    #expect(opened && b.cards == 1 && w.launched == ["Claude"] && w.place.app == "Claude" && w.body == body,"\(b.why())")
    #expect(w.posts == (goes ? [["Claude","Claude",body]] : []) && w.touched == before + (goes ? [.send] : []))
    #expect(b.results() == Array(repeating:"succeeded",count:commands.count - 1) + [goes ? "succeeded" : "skipped"],"\(b.results())")
    #expect(b.told("The commands before the card ran.") == !goes)
    if goes, let asked { #expect(pressed == asked + .seconds(answer == "tab" ? 0 : 5)) }
    else { #expect(!b.told("0 inputs were posted") && b.app.busy) }
    await b.end()
}

// Everything else behind open_app runs on at once and in order.
@MainActor @Test(arguments:["ordinary button","field and text","return","line break","unreadable","ordinary button of the app in front"])
func whatFollowsAnOpenedAppNeedsNoCard(next: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("Open Claude and go on"); try await b.look()
    w.exposed = next != "unreadable"
    let after: [Object] = switch next {
    case "field and text": [PolicyBench.click(.field),text("Hello")]
    case "return": [enter]
    case "line break": [text("a\nb")]
    case "unreadable": [PolicyBench.click(.send)]
    default: [PolicyBench.click(.other)]
    }
    let name = next.hasSuffix("in front") ? "Muse" : "Claude", start = b.t.clock.now
    var landed: ContinuousClock.Instant?
    w.onTouch = { landed = b.t.clock.now }; w.onText = { landed = b.t.clock.now }; w.onSend = { landed = b.t.clock.now }
    #expect(try await !b.act([["do":"open_app","name":name]] + after))
    #expect(b.cards == 0 && w.launched == [name] && landed == start)
    #expect(b.results() == Array(repeating:"succeeded",count:after.count + 1),"\(b.why())")
    await b.end()
}

// One card in each of these, before the act begins. An app that does not open ends the act.
@MainActor @Test(arguments:["declared","app in front","does not open"])
func aSendBehindOpenAppHasOneCard(how: String) async throws {
    let b = PolicyBench(), w = b.world, name = how == "declared" ? "Claude" : how == "app in front" ? "Muse" : "Broken"
    try await b.start("Open it and send the draft"); try await b.look()
    w.drafts = ["Claude":"Draft","Muse":"Draft"]
    let opened = try await b.act([["do":"open_app","name":name],PolicyBench.click(.send)],effect:how == "declared" ? "external" : "none") {
        #expect(w.launched.isEmpty && w.posts.isEmpty)
    }
    if how == "does not open" {
        #expect(!opened && b.cards == 0 && w.touched.isEmpty && w.posts.isEmpty && b.results().last == "skipped")
    } else {
        #expect(opened && b.cards == 1 && w.launched == [name] && w.posts.map(\.last) == ["Draft"] && b.results() == ["succeeded","succeeded"])
    }
    await b.end()
}
