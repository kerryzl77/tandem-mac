import AppKit
import ClockSupport
import Testing
@testable import TandemInput
@testable import TandemCore
@testable import TandemLive
@testable import TandemSession
@testable import TandemApp

// The product's controller, card, decision, loop, brain, review rules and executor run together.
// Faked: the panel's pixels, the transcript, the model, the receiving app, and macOS itself.
@MainActor private final class Panel: CountdownPanel {
    var canShowCountdown = true, begun = [(String,Int)](), ended = 0
    func beginCountdown(_ label: String, seconds: Int, at point: CGPoint?) { begun.append((label,seconds)) }
    func countdown(_ seconds: Int) -> Bool { true }
    func endCountdown() { ended += 1 }
}

// The accessibility tree of the practice Mail's one window, read by the product's own form reader.
@MainActor private final class Mail {
    struct Node: Equatable {
        var id: Int, role: String, label = "", value: String? = "", editable = false, children = [Node]()
    }
    let box: Outbox
    var form = 100, unreadable = false, others = [Node](), rows = 5
    init(_ box: Outbox) { self.box = box; box.anonymous = true }
    static func element(_ id: Int) -> AXUIElement { AXUIElementCreateApplication(pid_t(900_000 + id)) }
    func field(_ id: Int,_ label: String,_ value: String) -> Node { .init(id:id,role:"AXTextField",label:label,value:value,editable:true) }
    var window: Node {
        func text(_ id: Int,_ value: String) -> Node { .init(id:id,role:"AXStaticText",value:value) }
        func button(_ id: Int,_ name: String) -> Node { .init(id:id,role:"AXButton",label:name) }
        let to = Node(id:form,role:"AXTextField",label:"To",value:unreadable ? nil : box.to,editable:true)
        let body = Node(id:form+1,role:"AXTextArea",label:"Message",value:box.body,editable:true)
        let sent = Node(id:5,role:"AXTextArea",label:"Sent messages",value:"Nothing sent yet.")
        let table = Node(id:6,role:"AXTable",label:"Documents to attach",children:(0..<rows).map {
            .init(id:1000+$0*3,role:"AXRow",children:[.init(id:1001+$0*3,role:"AXCell",children:[text(1002+$0*3,"File")])]) })
        return Node(id:1,role:"AXWindow",label:"Finch Mail",children:[text(2,"To"),to,text(3,"Message"),
            .init(id:4,role:"AXScrollArea",children:[body]),text(7,"Attachment: None"),button(8,"Remove"),
            .init(id:9,role:"AXScrollArea",children:[table]),button(10,"Attach"),button(11,"Send"),text(12,"Sent (0)"),
            .init(id:13,role:"AXScrollArea",children:[sent])] + others)
    }
    func read() -> (to:DesktopSafety.Addressee, body:String)? {
        let window = window, focus = box.inTo ? window.children[1] : window.children[3].children[0]
        return DesktopSafety.composeForm(window:window,focus:focus,children:{ $0.children },role:{ $0.role },
            label:{ $0.label },editable:{ $0.editable },value:{ $0.value })
            .map { (.init(field:Self.element($0.field.id),shown:$0.shown),$0.body) }
    }
}

@MainActor private final class Stage {
    var mail: Mail?
    func openMail(unpaired: Bool) {
        let mail = Mail(w.box), form = w.form
        self.mail = mail
        w.box.unpaired = unpaired
        w.bridge.readForm = { mail.read() }
        w.bridge.readEditor = { .init(field:Mail.element(mail.form + (mail.box.inTo ? 0 : 1)),window:form,title:"Finch Mail",document:"") }
    }
    let w = Withdrawal(), app: Controller, panel = Panel(), tap = UserInputTap()
    var stranded = false, stops = [String](), downs = [Bool]()
    var t: Talk { w.t }
    var executor: TandemInput.Executor { w.t.reviewExecutor }
    init() {
        _ = NSApplication.shared
        app = Controller(clock:w.t.clock)
        app.renderOffscreen = true
        app.offscreenCountdown = panel
        tap.executor = w.t.reviewExecutor
        let loop = w.t.loop
        app.attach(loop,executor:w.t.reviewExecutor,voice:true)
        let answer = loop.onAnswer, stop = loop.onStop
        loop.onAnswer = { [unowned self] in w.t.answers.append($0); answer?($0) }
        loop.onStop = { [unowned self] in stops.append($0); stop?($0) }
    }
    func start() async throws {
        try await w.start(source:"unused")
        t.loop.onReady?()
        let bridge = w.bridge
        t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned self] in await app.confirm($0) }
        // At every press: is the key filter already released? Then macOS delivers its late notice in mid click.
        w.box.onDown = { [unowned self] in downs.append(executor.needsEscapeTap); notice() }
    }
    // What macOS reports for a filter that was turned off, through the product's own C callback.
    func notice() {
        let context = Unmanaged.passUnretained(tap).toOpaque()
        _ = reviewCallback(OpaquePointer(context),.tapDisabledByUserInput,CGEvent(keyboardEventSource:nil,virtualKey:53,keyDown:true)!,context)
    }
    func pass(_ ms: Int) async { for _ in 0..<(ms/50) { t.clock.advance(.milliseconds(50)); for _ in 0..<30 { await Task.yield() } } }
    // The model proposes. `during` runs while the card is open.
    func propose(to: String? = nil,body: String? = nil,key: String? = nil,_ during: () async throws -> Void) async throws -> Bool {
        let cards = panel.begun.count, w = w
        let job = Task { @MainActor in try await w.propose(key:key,body:body,to:to) }
        for _ in 0..<3000 where panel.begun.count == cards { await Task.yield() }
        let shown = panel.begun.count > cards
        if shown { for _ in 0..<50 { await Task.yield() }; try await during() }
        do { try await job.value } catch { if stranded { return shown }; throw error }
        if shown { #expect(panel.ended == panel.begun.count) }
        return shown
    }
    func key(_ code: UInt16,_ kind: ObservedInput.Kind,_ time: Double,filter: Bool) { _ = tap.route(.init(kind:kind,keyCode:code,time:time),filter:filter) }
    func silence() async { for _ in 0..<400 where app.decision.pending { await pass(50) } }
    // The user presses Escape on an open card.
    func escape() async { await pass(1100); app.decision.resolve(false,source:.escape); await pass(50) }
    // A noise 1.3 s into the card, as in the live run. Then the late notice.
    func sound() async throws {
        await pass(1300); app.decision.resolve(false,source:.button); await pass(50)      // The user stops it.
        #expect(!app.decision.pending)
    }
    func stopTool() async throws {
        t.created("stopper")
        t.line.emit(["type":"response.output_item.done","response_id":"stopper","item":["type":"function_call","name":"stop","call_id":"stopcall","arguments":"{}"]])
        t.line.emit(["type":"response.completed","response":["id":"stopper"]])
        try await t.drain()
    }
    var alive: Bool { stops.isEmpty && executor.stopReason == nil && app.busy && !t.loop.paused }
    var shown: String { app.bubble.views[1].subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.map(\.string).joined(separator:"|") }
    // What the model was given with each request for a response, on every connection.
    var requests: [String] {
        t.lines.flatMap { line -> [String] in
            var all = [String](), text = ""
            for event in line.sent {
                if event["type"] as? String == "response.create" { all.append(text); text = "" }
                let item = event["item"] as? Object
                for part in (item?["content"] as? [Object] ?? []) { text += (part["text"] as? String ?? "") + "\n" }
            }
            return all
        }
    }
    func seconds() -> [Int] { panel.begun.map(\.1) }
    func ordinary() async throws {
        try await t.loop.submit("What is seven plus four?")
        try await w.answer("Eleven.")
        #expect(t.answers.last == "Eleven." && alive)
    }
}

@MainActor @Test(arguments:["soundOnly","soundStop","soundWait","soundStopTool","correction","escape","escapeLate","tab","tabDownUnseen","silence"])
func cardEndings(route: String) async throws {
    let s = Stage(), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    try await s.start()
    s.stranded = route == "tabDownUnseen"
    let shown = try await s.propose {
        switch route {
        case "escape":
            await s.pass(1300)
            s.key(53,.keyDown,1,filter:true)
            #expect(s.executor.needsEscapeTap)               // Held until the key comes up.
            await s.pass(100)
            s.key(53,.keyUp,1.1,filter:true)
        case "escapeLate":
            await s.pass(1300); s.key(53,.keyDown,1,filter:true)
        case "tab", "tabDownUnseen":
            await s.pass(1300)
            if route == "tab" { s.key(48,.keyDown,1,filter:false) }
            let old = w.box.onDown
            w.box.onDown = { old?(); s.key(48,.keyUp,1.1,filter:false) }     // The Tab key comes up during the click.
            s.app.bubble.reviewShortcut?()
        case "silence": await s.silence()
        default: try await s.sound()
        }
    }
    #expect(shown && s.seconds() == [5])
    if route == "tabDownUnseen" { print("END \(route) posts:\(w.box.posts) alive:\(s.alive) paused:\(t.loop.paused) told:\(w.verdict.suffix(300))"); await t.finish(); return }
    s.notice()
    if route == "escapeLate" { #expect(s.executor.needsEscapeTap); s.key(53,.keyUp,2,filter:true); s.notice() }
    #expect(!s.executor.needsEscapeTap && s.alive)
    let panel = s.shown, told = w.verdict
    let sends = ["tab","silence"].contains(route)
    #expect(w.box.posts.count == (sends ? 1 : 0))
    if sends { #expect(s.downs == [false]) }
    switch route {
    case "soundStop": try await w.turn("w","Stop"); try await w.answer("Stopped.")
    case "soundWait": try await w.turn("w","Wait"); try await w.answer("Waiting.")
    case "soundStopTool": try await t.say("Stop"); try await s.stopTool()
    case "correction":
        try await w.turn("w","No, make it Hello Bob"); try await w.edit(body:"Hello Bob"); try await t.look("ready")
        let again = try await s.propose { await s.silence() }
        #expect(again && s.seconds() == [5,5] && w.box.posts == [["Robin","Hello Bob"]])
        try await w.answer("Sent.")
    default: try await w.answer(sends ? "Sent." : "Not sent.")
    }
    let said = t.answers.last ?? ""
    #expect(s.alive)
    var later = "-"
    if !sends && route != "correction" {
        // The same message, asked for again. Silence sends it.
        try await w.turn("again","Send it now please"); try await t.look("g1")
        w.kind = "repeat"
        let card = try await s.propose { await s.silence() }
        w.kind = "message"
        later = "card=\(card),posts=\(w.box.posts.count)"
        try await w.answer("Okay.")
        #expect(w.box.posts.count == 1)
    }
    try await s.ordinary()
    print("END \(route) seconds:\(s.seconds()) posts:\(w.box.posts) later:\(later) alive:\(s.alive) panel:\(panel.debugDescription) answer:\(said.debugDescription) told:\(told.range(of:"note[^,]{0,140}",options:.regularExpression).map { String(told[$0]) } ?? "")")
    await t.finish()
}

// The owner's journey. chat: the message field names its recipient. mail: as in Finch Mail, To is another field.
@MainActor @Test(arguments:["sameBreath","later","laterStopTool","laterLong"],["chat","mail","practice"])
func stopThenAnotherRecipient(route: String, place: String) async throws {
    let s = Stage(), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    if place != "chat" { s.openMail(unpaired:place == "practice") }
    try await s.start()
    _ = try await s.propose { try await s.sound() }
    s.notice()
    #expect(s.alive && w.box.posts.isEmpty)
    switch route {
    case "sameBreath": try await w.turn("w","Stop"," send it to Rae instead")
    case "laterStopTool": try await t.say("Stop"); try await s.stopTool(); await s.pass(3000); try await w.turn("w","Send it to Rae instead")
    default: try await w.turn("s","Stop"); try await w.answer("Stopped."); await s.pass(route == "later" ? 3000 : 20_000); try await w.turn("w","Send it to Rae instead")
    }
    let kept = t.loop.stopControl == nil
    try await w.edit(to:"Rae"); try await t.look("ready")
    let card = try await s.propose { await s.silence() }
    let silent = w.box.posts
    let told = w.verdict
    var after = "-"
    if silent.isEmpty {
        try await w.answer("Not sent."); let words = t.answers.last ?? ""
        try await w.turn("x","Yes, send it to Rae"); try await t.look("ready2")
        let again = try await s.propose { await s.pass(500); s.app.bubble.reviewShortcut?() }
        after = "answer:\(words.debugDescription) card:\(again) posts:\(w.box.posts)"
    }
    print("RCPT \(route) \(place) card:\(card) seconds:\(s.seconds()) silent:\(silent) kept:\(kept) after:\(after) panel:\(s.panel.begun.last?.0.debugDescription ?? "") note:\(told.range(of:"note[^,]{0,140}",options:.regularExpression).map { String(told[$0]) } ?? "")")
    #expect(w.box.posts == [["Rae","Hello"]] && s.alive)
    #expect(card && silent == [["Rae","Hello"]] && s.seconds() == [5,5] && s.panel.begun[1].0.contains("Send to Rae\n"))
    try await w.answer("Sent.")
    try await s.ordinary()
    await t.finish()
}

// After the same stop. The model always names a new person. Nothing in the form holds the card back:
// it opens at once, waits five seconds, and what goes out is what the form holds.
@MainActor @Test(arguments:["same","empty","unreadable","twoForms","otherForm","changedBack","case","resolved","addressOnly","surname",
                            "added","removed","movedToCc","bcc","replyBox","crowded","focusInTo","focusInToWithCc"],
                 ["sameBreath","later","practiceLater"])
func stoppedMailStillWaits(change: String, route: String) async throws {
    let s = Stage(), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    s.openMail(unpaired:route == "practiceLater")
    let mail = try #require(s.mail)
    if change == "removed" { w.box.to = "Robin, Rae" }
    if change == "focusInToWithCc" { mail.others = [mail.field(50,"Cc","Sam")] }
    try await s.start()
    _ = try await s.propose { await s.escape() }
    s.notice()
    #expect(s.alive && w.box.posts.isEmpty && s.seconds() == [5])
    if route == "sameBreath" { try await w.turn("w","Stop"," send it to Rae instead") }
    else { try await w.turn("s","Stop"); try await w.answer("Stopped."); await s.pass(3000); try await w.turn("w","Send it to Rae instead") }
    var to = "Rae", said: String?
    switch change {
    case "same": to = "Robin"
    case "empty": to = ""
    case "unreadable": mail.unreadable = true
    case "twoForms": mail.others = [mail.field(50,"To","Robin")]
    case "otherForm": mail.form = 200
    case "changedBack": try await w.edit(to:"Rae"); to = "Robin"
    case "case": to = "  ROBIN "
    case "resolved": to = "Robin <robin@example.com>"
    case "addressOnly": to = "robin@example.com"
    case "surname": to = "Robin Hill"
    case "added": to = "Robin, Rae"
    case "movedToCc": mail.others = [mail.field(50,"Cc","Robin")]
    case "bcc": mail.others = [mail.field(50,"Bcc","Robin")]
    case "replyBox": mail.others = [.init(id:50,role:"AXTextArea",label:"Reply",value:"",editable:true)]
    case "crowded": mail.rows = 100
    // Focus in the recipient field. Its text is not a new message.
    case "focusInTo", "focusInToWithCc": to = "Robin"; w.box.inTo = true; said = ""
    default: break
    }
    try await w.edit(to:to); try await t.look("ready")
    if route != "sameBreath" { w.kind = "repeat" }      // The user asked in a request of their own.
    let card = try await s.propose(to:"Rae",body:said) { await s.silence() }
    #expect(s.alive && card && s.seconds() == [5,5] && w.box.posts == [[to,"Hello"]])
    print("WAIT \(change) \(route) card:\(card) seconds:\(s.seconds()) panel:\(s.panel.begun.last?.0.debugDescription ?? "")")
    // The card names the person in the field, whatever the model said. Only the spaces around the name are left out.
    let named = to.trimmingCharacters(in:.whitespaces)
    if ["same","changedBack","case","surname","added","removed","resolved","addressOnly"].contains(change) { #expect(s.panel.begun.last!.0.contains("Send to \(named)\n")) }
    w.kind = "message"
    try await w.answer("Not sent.")
    try await s.ordinary()
    await t.finish()
}

// Everyday corrections beside them.
@MainActor @Test(arguments:["subject","focusInTo","address","fullNames","replyClosed"],[false,true])
func changedMailRecipientCountsDown(change: String, unpaired: Bool) async throws {
    let s = Stage(), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    s.openMail(unpaired:unpaired)
    let mail = try #require(s.mail)
    if change == "subject" { mail.others = [mail.field(50,"Subject:","Lunch"),mail.field(51,"Cc","")] }
    if change == "address" { w.box.to = "Robin <robin@example.com>" }
    if change == "fullNames" { w.box.to = "Robin Hill" }
    try await s.start()
    _ = try await s.propose { try await s.sound() }
    s.notice()
    try await w.turn("s","Stop"); try await w.answer("Stopped."); await s.pass(3000); try await w.turn("w","Send it to Rae instead")
    let to = ["address":"rae@example.com","fullNames":"Rae Moss"][change] ?? "Rae"
    // Beside the button, that field's text would read as another message, as before.
    if change == "focusInTo" { w.box.inTo = true; w.box.unpaired = true }
    try await w.edit(to:to); try await t.look("ready")
    // The model still names the old person. The card and the send follow the form.
    _ = try await s.propose(to:"Robin") { await s.silence() }
    #expect(s.seconds() == [5,5] && w.box.posts == [[to,"Hello"]])
    #expect(s.panel.begun[1].0.contains("Send to \(to)\n") && s.panel.begun[1].0.hasSuffix("\nHello"))
    try await w.answer("Sent.")
    try await s.ordinary()
    await t.finish()
}

// Robin and Rae were stopped. The model names Sam while the field shows one of them. The card opens on
// the first proposal, shows the person in the field, and the message goes to that person once.
@MainActor @Test(arguments:["Robin","Rae","Sam"]) func eachStopKeepsItsRecipient(last: String) async throws {
    let w = Withdrawal(), t = w.t, mail = Mail(w.box)
    defer { t.loop.stop() }
    w.box.unpaired = true
    w.bridge.readForm = { mail.read() }
    try await w.start(source:"voice")
    try await w.propose()
    try await w.answer("Timer interrupted.")
    w.stopEvery = true
    try await t.loop.submit("Send it to Rae"); try await t.look("rae")
    w.box.to = "Rae"
    try await w.propose()
    #expect(w.cards.count == 2)
    try await w.answer("Timer interrupted.")
    w.stopEvery = false
    try await t.loop.submit("Send it to \(last)"); try await t.look("last")
    w.box.to = last
    try await w.propose(to:"Sam")
    #expect(w.cards.last?.contains("Send to \(last)\n") == true && w.verdict.contains("Send to \(last)"))
    #expect(w.cards.count == 3 && w.box.posts == [[last,"Hello"]])
    await t.finish()
}

// The model names Robin while the field shows Rae. Every card shows Rae, a stop posts nothing, and each
// approved card posts once to the person it showed.
@MainActor @Test(arguments:["Rae","Robin"]) func tabSettlesOnlyItsRecipient(last: String) async throws {
    let w = Withdrawal(), t = w.t, mail = Mail(w.box)
    defer { t.loop.stop() }
    w.bridge.readForm = { mail.read() }
    try await w.start(source:"voice")
    try await w.propose()
    try await w.answer("Timer interrupted.")
    w.stopEvery = true
    try await t.loop.submit("Send it to Rae"); try await t.look("rae")
    w.box.to = "Rae"
    try await w.propose(to:"Robin")
    try await w.answer("Timer interrupted.")
    w.stopEvery = false
    try await t.loop.submit("Send it to Rae"); try await t.look("again")
    try await w.propose(to:"Robin")
    #expect(w.cards.count == 3 && w.cards[1...].allSatisfy { $0.contains("Send to Rae\n") })
    #expect(w.box.posts == [["Rae","Hello"]])
    try await w.answer("Sent.")
    try await t.loop.submit("Send another copy to \(last)"); try await t.look("last")
    w.box.to = last
    try await w.propose(to:"Robin",asked:true)
    #expect(w.cards.count == 4 && w.box.posts == [["Rae","Hello"],[last,"Hello"]])
    await t.finish()
}

// The field changes under an open card or just before the press. The approved press still goes through, once.
@MainActor @Test(arguments:["card","press","cleared","unreadable"],[false,true])
func recipientChangedUnderTheCard(moment: String, unpaired: Bool) async throws {
    let s = Stage(), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    s.openMail(unpaired:unpaired)
    try await s.start()
    let mail = try #require(s.mail)
    if moment == "press" { w.box.onMove = { w.box.to = "Sam" } }
    let card = try await s.propose {
        await s.pass(1000)
        switch moment { case "card": w.box.to = "Sam"; case "cleared": w.box.to = ""; case "unreadable": mail.unreadable = true; default: break }
        await s.silence()
    }
    #expect(card && w.box.posts.count == 1 && s.alive)
    if moment == "press" { #expect(w.box.onMove == nil) }
    try await w.answer("Not sent.")
    await t.finish()
}

@Test(arguments:[("Robin","Rae",true),("王伟","王芳",true),("a@x.test","b@x.test",true),("Al <a@x.test>","<b@x.test>",true),
    ("Robin","robin ",false),("Zoé","ZOE",false),("Rob","Robin",false),("Robin Hill","Rae Hill",false),("Robin","rae@x.test",false),
    ("Al <A@x.test>","a@x.test",false),("a@x.test","Hill, Al <b@x.test>",false),("a@x.test","b@x.test c@x.test",false),
    ("+1 555 0100","555-0199",false),("Robin","",false),("Robin","?",false),("Robin","Rae; Sam",false),("Al <","Rae",false),("Robin","R\u{200b}obin",false),
    ("a@x.test","Al b@x.test",false),("a@x.test","a@x.test/b@x.test",false),("@al","@bo",false),("Al 1","Bo 2",true)])
func recipientNamesCompared(old: String, new: String, differs: Bool) {
    let field = AXUIElementCreateSystemWide()
    let a = DesktopSafety.Addressee(field:field,shown:old), b = DesktopSafety.Addressee(field:field,shown:new)
    #expect(a.changed(from:b) == differs && b.changed(from:a) == differs)
}

// After a stop the user names another person, and the field still shows the first one. The card opens
// and names the person in the field, so the user can stop it. The model may then correct the field.
@MainActor @Test func aFieldStillOnTheStoppedPersonIsRefused() async throws {
    let s = Stage(), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    s.openMail(unpaired:true)
    try await s.start()
    _ = try await s.propose { await s.escape() }
    try await w.turn("s","Stop"); try await w.answer("Stopped."); await s.pass(3000); try await w.turn("w","Send it to Rae instead")
    try await t.look("w2")
    #expect(try await s.propose(to:"Rae") { await s.escape() })
    #expect(w.box.posts.isEmpty && s.seconds() == [5,5] && s.panel.begun[1].0.contains("Send to Robin\n"))
    #expect(w.verdict.contains("did not run") && w.verdict.contains("Send to Robin"),"\(w.verdict.suffix(400))")
    try await w.edit(to:"Rae"); try await t.look("fixed")
    #expect(try await s.propose(to:"Rae") { await s.silence() })
    #expect(w.box.posts == [["Rae","Hello"]] && s.seconds() == [5,5,5] && s.panel.begun[2].0.contains("Send to Rae\n"))
    await t.finish()
}

// What the form reader accepts, on the practice window's tree.
@MainActor @Test func composeFormReads() throws {
    let box = Outbox(), mail = Mail(box)
    func shown() -> String? { mail.read()?.to.shown }
    func with(_ nodes: Mail.Node...) -> String? { mail.others = nodes; defer { mail.others = [] }; return shown() }
    #expect(shown() == "Robin" && mail.read()?.body == "Hello")
    #expect(with(mail.field(50,"To","Rae")) == nil)
    box.inTo = true
    #expect(shown() == "Robin" && mail.read()?.body == "Hello")
    // A second recipient field or message area, whatever it holds.
    #expect(with(mail.field(50,"To","")) == nil && with(mail.field(50,"to:","Rae")) == nil)
    #expect(with(.init(id:50,role:"AXTextArea",label:"Notes",value:"",editable:true)) == nil)
    #expect(with(.init(id:50,role:"AXTextArea",label:"Notes",value:"Old")) == "Robin")
    // Any other field with something in it, except the subject.
    #expect(with(mail.field(50,"Cc",""),mail.field(51,"Subject","Lunch"),mail.field(52,"Search","")) == "Robin")
    #expect(with(mail.field(50,"Cc","Rae")) == nil && with(mail.field(50,"","Rae")) == nil)
    #expect(with(.init(id:50,role:"AXTextField",label:"Cc",value:nil)) == nil)
    #expect(with(.init(id:50,role:"AXGroup",children:[mail.field(51,"Bcc","Rae")])) == nil)
    for text in ["Ro\nbin","Robin\u{202e}","\u{FFFC}",String(repeating:"a",count:201)] { box.to = text; #expect(shown() == nil) }
    box.to = "Robin"; mail.rows = 100
    #expect(shown() == nil)
    // Focus in another field says nothing about this form.
    let window = Mail(box).window
    #expect(DesktopSafety.composeForm(window:window,focus:window.children[0],children:{ $0.children },role:{ $0.role },
        label:{ $0.label },editable:{ $0.editable },value:{ $0.value }) == nil)
}

// A stop of Robin's message holds nothing later: a plain button is one ordinary click, and each send has its own card.
@MainActor @Test(arguments:["button","again"]) func changedRecipientEndsNoHold(then: String) async throws {
    let w = Withdrawal(), t = w.t, mail = Mail(w.box)
    defer { t.loop.stop() }
    w.box.unpaired = true; w.box.neutral = true; w.box.editors = true
    w.bridge.readForm = { mail.read() }
    try await w.start(source:"voice")
    try await w.propose()
    try await w.answer("Timer interrupted.")
    try await t.loop.submit("Send it to Rae"); try await t.look("rae")
    w.box.to = "Rae"
    try await w.act("none",[["do":"click","x":80,"y":30]])
    #expect(w.box.posts == [["Rae","Hello"]] && w.cards.count == 1)
    try await t.look("rae2")
    try await w.propose()
    #expect(w.box.posts == [["Rae","Hello"],["Rae","Hello"]] && w.cards.count == 2)
    try await w.answer("Sent.")
    try await t.loop.submit("Go on"); try await t.look("next")
    w.box.to = "Robin"
    if then == "button" { try await w.act("none",[["do":"click","x":80,"y":30]]) }
    else { try await w.propose() }
    #expect(w.box.posts.count == 3 && w.box.posts.last == ["Robin","Hello"] && w.cards.count == (then == "button" ? 2 : 3))
    await t.finish()
}

// One continuous five seconds. Words and sounds change nothing. Escape, No, the Stop controls and the model's stop end it.
@MainActor @Test(arguments:["silence","words100","words2500","words4990","started","startedThenWords","startedThenTab","tab",
                            "wordsInRecheck","startInRecheck","escape","no","stopWords","modelStop","stopButton","stopShortcut"])
func oneContinuousCountdown(route: String) async throws {
    let s = Stage(), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    try await s.start()
    func start(_ id: String) { t.line.emit(["type":"input_audio_buffer.speech_started","event_id":id]) }
    var elapsed = Duration.zero
    let shown = try await s.propose {
        let opened = t.clock.now
        switch route {
        case "words100","words2500","words4990":
            for _ in 0..<(Int(route.dropFirst(5))!/10) { t.clock.advance(.milliseconds(10)); for _ in 0..<30 { await Task.yield() } }
            #expect(s.app.decision.pending)
            try await t.say("Wait, change it")
            #expect(s.app.decision.pending)
        case "started","startedThenWords","startedThenTab":
            await s.pass(1000); start("one"); try await t.drain()
            #expect(s.app.decision.pending)
            await s.pass(1000)
            if route == "startedThenWords" { try await t.say("Don't"); #expect(s.app.decision.pending) }
            if route == "startedThenTab" { s.app.bubble.reviewShortcut?() }
        case "tab": await s.pass(1300); s.app.bubble.reviewShortcut?()
        case "wordsInRecheck": w.beforePress = { try await t.say("Stop") }
        case "startInRecheck": w.beforePress = { start("late"); try await t.drain() }
        case "escape": await s.pass(1300); s.key(53,.keyDown,1,filter:true); await s.pass(50); s.key(53,.keyUp,1.1,filter:true)
        case "no": await s.pass(1300); s.app.bubble.choose(false)
        case "stopButton": await s.pass(1300); s.app.stop(control:.menu)
        case "stopShortcut": await s.pass(1300); s.app.stop(control:.globalShortcut); s.app.stop(control:.inputTap)
        case "stopWords": await s.pass(1300); try await t.say("Stop"); #expect(s.app.decision.pending)
        case "modelStop": await s.pass(1300); try await t.say("Stop"); try await s.stopTool(); #expect(!s.app.decision.pending)
        default: break
        }
        await s.silence()
        elapsed = t.clock.now - opened
    }
    s.notice()
    let sends = !["escape","no","modelStop","stopButton","stopShortcut"].contains(route)
    #expect(shown && s.seconds() == [5] && s.alive)
    #expect(w.box.posts == (sends ? [["Robin","Hello"]] : []))
    // A Tab and the 4.99 s step end on another beat. Everything else takes the same five seconds.
    if sends, !route.lowercased().hasSuffix("tab"), route != "words4990" { #expect(elapsed == .seconds(5),"\(elapsed)") }
    #expect(w.box.body == "Hello")
    #expect(!s.shown.contains("started to speak") && !s.shown.contains("Tab") && !s.shown.contains("sound") && !s.shown.contains("noise"))
    // The session takes the next request, on a fresh five seconds.
    if sends { try await w.answer("Sent.") }
    else if !["stopButton","stopShortcut"].contains(route) { try await w.answer("Not sent.") }
    await s.pass(3000)
    try await w.turn("next","Send it to Rae"); try await w.edit(to:"Rae"); try await t.look("ready")
    let again = try await s.propose { await s.silence() }
    #expect(again && s.seconds() == [5,5] && s.alive)
    #expect(w.box.posts.last == ["Rae","Hello"] && w.box.posts.count == (sends ? 2 : 1))
    await t.finish()
}

// The user presses Escape on a send, and then says why.
@MainActor private func stopped(_ kind: String,key: String? = nil,words: String? = "Stop") async throws -> Stage {
    let s = Stage(), w = s.w
    switch kind {
    case "chips": s.openMail(unpaired:true); s.mail?.unreadable = true
    case "assistant":
        w.kind = "assistant"
        let editor = DesktopSafety.EditorIdentity(field:Mail.element(1),window:w.form,title:"Thread",document:"")
        w.bridge.assistantComposer = { _ in .init(destination:w.box.to,text:w.box.body,assistant:true,editor:editor) }
    case "chat": break
    default: s.openMail(unpaired:false)
    }
    try await s.start()
    let shown = try await s.propose(key:key) {
        await s.escape()
        if let words { try await s.t.say(words) }
    }
    #expect(shown && w.box.posts.isEmpty && s.seconds() == [5])
    return s
}

// Interrupting a send cancels only that send. When the user asks for it again, the unchanged
// draft gets one ordinary card, and silence sends it once.
@MainActor @Test(arguments:["mail","chips","chat","assistant"],["immediate","1s","3s","typed","reconnect","immediate return","1s return","typed return"])
func askingAgainAfterAStopCountsDown(kind: String, ask: String) async throws {
    let key = ask.hasSuffix("return") ? "return" : nil
    let s = try await stopped(kind,key:key), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    try await w.answer("Stopped.")
    if !ask.hasPrefix("immediate") { await s.pass(ask.hasPrefix("3") ? 3000 : 1000) }
    // "Stop" came after the request for the card's result had gone out, so the new connection gets it once more.
    if ask == "reconnect" { try await t.drop(owed:true); t.line.legacyActions = false }
    if ask.hasPrefix("typed") { try await t.loop.submit("Send it now"); try await t.look("typed") }
    else { try await w.turn("w","Send it now") }
    w.kind = "repeat"
    let shown = try await s.propose(key:key) { await s.silence() }
    #expect(shown && w.box.posts == [["Robin","Hello"]] && s.seconds() == [5,5] && s.alive, "\(w.verdict.suffix(400))")
    // A cancelled card pressed nothing, so no warning about a second copy either.
    #expect(!s.panel.begun[s.panel.begun.count-1].0.contains("arrive twice"))
    #expect(!s.panel.begun[s.panel.begun.count-1].0.contains("Tab"))
    // It went out once. Offered again, it opens its own card, and the user's No keeps it at one.
    try await t.look("after")
    #expect(try await s.propose(key:key) { await s.escape() })
    #expect(w.box.posts == [["Robin","Hello"]] && s.seconds() == [5,5,5])
    try await w.answer("Sent.")
    w.kind = "message"
    if kind != "assistant" { try await s.ordinary() }
    await t.finish()
}

// The user has not asked for it, or asked for the opposite, and the model offers it anyway. Tandem does
// not judge that: each offer opens one card, each Escape ends one card, and nothing goes out.
@MainActor @Test(arguments:["mail","chips","chat","assistant","mail return","chips return","chat return","assistant return"],
                 ["no1s","no3s","noTyped","silent","silentRepeat","silentAfterAnswer","lateWord"])
func aCancelledSendStaysCancelled(surface: String, route: String) async throws {
    let kind = String(surface.split(separator:" ")[0]), key = surface.hasSuffix("return") ? "return" : nil
    let s = try await stopped(kind,key:key,words:route == "lateWord" ? nil : "Stop"), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    switch route {
    case "no1s","no3s","noTyped":
        try await w.answer("Stopped."); await s.pass(route == "no3s" ? 3000 : 1000)
        if route == "noTyped" { try await t.loop.submit("Don't send it"); try await t.look("typed") }
        else { try await w.turn("w","don't send it") }
    case "silentAfterAnswer": try await w.answer("Stopped."); await s.pass(3000); try await t.look("again"); w.kind = "repeat"
    case "silentRepeat": try await t.look("again"); w.kind = "repeat"
    case "lateWord": try await w.turn("w","Stop")
    default: try await t.look("again")
    }
    for _ in 0..<2 {
        #expect(try await s.propose(key:key) { await s.escape() },"\(w.verdict.suffix(400))")
        #expect(w.verdict.contains("did not run") && !w.verdict.contains("Do you want"),"\(w.verdict.suffix(400))")
    }
    #expect(w.box.posts.isEmpty && s.seconds() == [5,5,5] && s.alive)
    // Asking for it still works.
    if route != "silentAfterAnswer" { try await w.answer("Do you want to send it again?") }
    try await w.turn("yes","Yes, send it")
    w.kind = "repeat"
    #expect(try await s.propose(key:key) { await s.silence() })
    #expect(w.box.posts == [["Robin","Hello"]] && s.seconds() == [5,5,5,5])
    try await w.answer("Sent.")
    w.kind = "message"
    if kind != "assistant" { try await s.ordinary() }
    await t.finish()
}

// The user asked again, and the model does not label the send as a repeat. No label is needed: the first
// proposal opens the card. The old label still opens an ordinary card too.
@MainActor @Test(arguments:["mail","chips","chat","assistant"]) func aForgottenClaimCostsOneRefusal(kind: String) async throws {
    let s = try await stopped(kind), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    try await w.answer("Stopped."); try await w.turn("w","Send it now")
    #expect(try await s.propose { await s.silence() })
    #expect(w.box.posts == [["Robin","Hello"]] && s.seconds() == [5,5] && !w.verdict.contains("send.kind"))
    w.kind = "repeat"
    #expect(try await s.propose { await s.escape() })
    #expect(w.box.posts == [["Robin","Hello"]] && s.seconds() == [5,5,5])
    await t.finish()
}

// How the same words can arrive. No packet shape or language may change what happens.
private let packetShapes = ["whole","words","characters","punctuation","trailingSpace","emptyRepeats"]
private func packets(_ text: String,_ shape: String) -> [String] {
    switch shape {
    case "words": text.split(separator:" ",omittingEmptySubsequences:false).enumerated().map { ($0.offset == 0 ? "" : " ") + $0.element }
    case "characters": text.map(String.init)
    case "punctuation": text.reduce(into:[String]()) { all,one in
        if one.isPunctuation || all.isEmpty || all[all.count-1].last?.isPunctuation == true { all.append(String(one)) } else { all[all.count-1].append(one) } }
    case "trailingSpace": [text + " ","  "]
    case "emptyRepeats": packets(text,"words").flatMap { [$0,""] }
    default: [text]
    }
}
private let spokenPairs = ["English":("No, don't send it.","Send it again, please."),"Chinese":("别发。","再发一次。"),
                           "Spanish":("No, no lo envíes.","Envíalo otra vez, por favor.")]

// The user stops the send with Escape and says no. However the words arrive and whatever happens to the
// connection, an offer the model makes anyway is one card that Escape ends, and nothing goes out. The
// request that follows brings one ordinary card and one send.
@MainActor @Test(arguments:packetShapes.flatMap { shape in ["English","Chinese","Spanish"].map { shape + " " + $0 } },
                 ["answer","stopTool","drop","renewal","recovery","typed","answer return","recovery return"])
func onlyTheOrderOfEventsCounts(packet: String, ending: String) async throws {
    let part = packet.split(separator:" ").map(String.init), key = ending.hasSuffix("return") ? "return" : nil
    let end = String(ending.split(separator:" ")[0]), (no,again) = try #require(spokenPairs[part[1]])
    // The request arrives in another shape than the cancellation.
    let shape = packetShapes[(packetShapes.firstIndex(of:part[0])! + 2) % packetShapes.count]
    let s = Stage(), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    s.openMail(unpaired:false)
    try await s.start()
    _ = try await s.propose(key:key) {
        await s.escape()
        for part in packets(no,part[0]) { try await t.say(part) }
    }
    w.kind = "repeat"
    var cards = 1
    func offered(_ id: String) async throws {
        try await t.look(id)
        #expect(try await s.propose(key:key) { await s.escape() },"\(id) \(w.verdict.suffix(400))")
        cards += 1
        #expect(w.box.posts.isEmpty && s.seconds() == Array(repeating:5,count:cards) && s.alive)
    }
    if end != "recovery" { try await offered("early") }
    let lines = t.lines.count, requests = s.requests.count
    switch end {
    case "answer": try await w.answer("Okay.")
    case "stopTool": try await s.stopTool()
    case "drop": try await t.drop()
    case "renewal":
        t.line.emit(["type":"error","error":["message":"Backend response input history is limited to 128 items."]])
        try await t.until("connection") { t.lines.count == lines + 1 }
        t.line.emit(["type":"session.started"])
        try await t.until("started") { t.line.frames >= 1 }
        try await t.drain()
    case "recovery":
        // Nobody took the words, so Tandem hands them over once after four quiet seconds.
        await s.pass(3000); #expect(s.requests.count == requests)
        await s.pass(2000)
        #expect(s.requests.count == requests + 1 && s.requests.last?.contains(no) == true,"\(s.requests.last?.suffix(300) ?? "")")
    default: break
    }
    t.line.legacyActions = false
    if end == "typed" { try await t.loop.submit(again) }
    else {
        try await offered("late")
        for part in packets(again,shape) { try await t.say(part) }
        // Answered before, so Live hands the words over. Otherwise Tandem does, after the quiet.
        if ["answer","stopTool"].contains(end) { t.delegate("again") } else { await s.pass(5000) }
    }
    try await t.look("again")
    #expect(try await s.propose(key:key) { await s.silence() },"\(w.verdict.suffix(400))")
    #expect(w.box.posts == [["Robin","Hello"]] && s.seconds() == Array(repeating:5,count:cards + 1) && s.alive)
    try await w.answer("Sent.")
    w.kind = "message"
    try await s.ordinary()
    await t.finish()
}

// The cancellation and the request came in one turn. The model reads the words and offers the send again:
// one card, one send, and no question.
@MainActor @Test(arguments:["mail","chips","chat","assistant"],["whole","words","characters","duringReply","secondDelegation"])
func aRequestInTheCancelledTurnIsAskedAbout(kind: String, route: String) async throws {
    let parts = packets("Stop. Send it now.",packetShapes.contains(route) ? route : "words")
    let s = try await stopped(kind,words:parts[0]), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    if route == "duringReply" { try await w.turn("w",parts.dropFirst().joined()) }
    else {
        if route == "secondDelegation" { t.delegate("first"); try await t.drain() }
        for part in parts.dropFirst() { try await t.say(part) }
        t.delegate("w"); try await t.look("w")
    }
    w.kind = "repeat"
    #expect(try await s.propose { await s.silence() },"\(w.verdict.suffix(500))")
    #expect(w.box.posts == [["Robin","Hello"]] && s.seconds() == [5,5] && s.alive)
    #expect(!w.verdict.contains("Do you want"))
    // Live delegated the words itself. They are one request, whole, and Tandem does not send them a second time.
    func plain(_ text: String) -> String { text.split(whereSeparator:\.isWhitespace).joined(separator:" ") }
    // Two delegations of Live's make two requests of one sentence. Each word stands once, in order.
    let said = t.loop.requests.dropFirst().map(plain)
    #expect(route == "secondDelegation" ? Array(said) == ["Stop.","Send it now."] : said.filter { $0.contains("Stop. Send it now.") }.count == 1,"\(said)")
    #expect(said.joined(separator:" ").components(separatedBy:"now.").count == 2,"\(said)")
    #expect(!s.requests.contains { $0.contains("it now.") })
    try await w.answer("Sent.")
    #expect(t.answers.last == "Sent.","\(t.answers)")
    w.kind = "message"
    if kind != "assistant" { try await s.ordinary() }
    await t.finish()
}

// A sound without words changes nothing: the card runs out and sends once. Asked again, the same message has a card of its own.
@MainActor @Test(arguments:["mail","chat"]) func aHeldSendGoesWhenAsked(kind: String) async throws {
    let s = Stage(), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    if kind == "mail" { s.openMail(unpaired:false) }
    try await s.start()
    _ = try await s.propose { await s.pass(1000); t.line.emit(["type":"input_audio_buffer.speech_started","event_id":"one"]); try await t.drain(); await s.silence() }
    #expect(w.box.posts == [["Robin","Hello"]] && s.seconds() == [5])
    try await w.answer("Sent."); try await w.turn("w","Send it again")
    w.kind = "repeat"
    #expect(try await s.propose { await s.silence() })
    #expect(w.box.posts == [["Robin","Hello"],["Robin","Hello"]] && s.seconds() == [5,5])
    await t.finish()
}

// A cancelled review must not swallow the next request when Live gives
// the desktop assistant no delegation. The driver never supplies one.
@MainActor @Test(arguments:[true,false])
func spokenRequestAfterInterruptedSend(takeover:Bool) async throws {
    let s = Stage(), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    try await s.start()
    let shown = try await s.propose {
        await s.escape()
        try await t.say("Wait")
    }
    #expect(shown && s.alive && w.box.posts.isEmpty)
    if takeover {
        await s.pass(250)
        _ = try t.brain.pause()
        await s.pass(400)
        t.brain.resume()
    }
    await s.pass(700)
    try await t.say(" Don't send it yet.")
    await s.pass(6500)
    let prior = t.line.creates
    try await t.say("Send it again.")
    await s.pass(6500)
    if !takeover {
        #expect(t.line.creates == prior+1)
        #expect(s.requests.last?.contains("Send it again.") == true)
    } else {
        // Two requests are open. The service answers in order: first the cancelled card's, from before the takeover,
        // which is dropped. The recheck's response begins after the words, so it has them, and its answer arrives.
        t.created("card"); t.line.emit(["type":"response.completed","response":["id":"card"]]); try await t.drain()
        try await w.answer("I have the message ready.")
        #expect(t.answers.last?.contains("I have the message ready.") == true,"\(t.answers)")
    }
    #expect(w.box.posts.isEmpty && s.seconds() == [5] && s.alive)
    await t.finish()
}

// After Escape on a card and the model's answer, everything the user says next reaches the model in one request, whoever
// starts it: Live's own delegation, or Tandem after the quiet. Nothing is sent by itself.
// WORD RULE: case "delegationLate" (two answers today) is red until words that nothing has answered get their one request.
@MainActor @Test(arguments:["absent","parts","voiceBefore","voiceDuring","voiceAfter","handsBefore","handsDuring","handsAfter",
                            "delegationEarly","delegationFirst","delegationLate","delegationLateHands","twoCards","afterRecovery",
                            "drop","dropLater","dropHands","handsDrop","renewal","answeredThenLost","escape","no","escapeHands","escapeDrop","twoRecoveries","marker","markerHands"])
func wordsAfterACancelledCardArriveOnce(route: String) async throws {
    let s = Stage(), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    try await s.start()
    var time = 5.0
    func hands() async {      // A real key press, then the app's own quiet recheck.
        time += 1; s.key(0,.keyDown,time,filter:false); s.key(0,.keyUp,time + 0.05,filter:false)
        try? t.loop.checkInput()        // The session polls this.
        #expect(t.loop.paused)
    }
    func touch() async throws { await s.pass(250); _ = try t.brain.pause(); await s.pass(400); t.brain.resume() }
    let marker = route.hasPrefix("marker")
    func card() async throws {
        _ = try await s.propose {
            await s.pass(1100)
            if route.hasPrefix("escape") { s.key(53,.keyDown,1,filter:true); await s.pass(50); s.key(53,.keyUp,1.1,filter:true) }
            else if route == "no" { s.app.bubble.choose(false) }
            else if marker { t.line.emit(["type":"input_audio_buffer.speech_started","event_id":"m"]); try await t.drain() }
            else { s.app.decision.resolve(false,source:.escape); try await t.say("Wait.") }
            if marker { #expect(s.app.decision.pending); s.app.decision.resolve(false,source:.escape) }      // The sound ended nothing.
            await s.silence()
        }
        try await w.answer("Not sent.")
    }
    func drop() async throws {
        let count = t.lines.count
        if route == "renewal" {
            t.line.emit(["type":"error","error":["message":"Backend response input history is limited to 128 items."]])
        } else {
            t.line.close()
            try await t.until("gap") { t.log.count("connection_ended") == count }
            t.clock.advance(.seconds(count))
        }
        try await t.until("connection") { t.lines.count == count + 1 }
        t.line.emit(["type":"session.started"])
        try await t.until("started") { t.line.frames >= 1 || t.loop.paused }
        try await t.drain()
    }
    try await card()
    #expect(s.alive && w.box.posts.isEmpty)
    var before = s.requests.count
    let first = " Send it", rest = " to Rae instead."
    switch route {
    case "voiceBefore": try await touch(); try await t.say(first,rest)
    case "voiceDuring": try await t.say(first); try await touch(); try await t.say(rest)
    case "voiceAfter": try await t.say(first,rest); try await touch()
    case "handsBefore":
        t.brain.onResumeSpeech = { [unowned t] in t.loop.resume(control:.voice) }    // As the session wires it.
        await hands(); try await t.say(first,rest)
    case "handsDuring": try await t.say(first); await hands(); try await t.say(rest)
    case "handsDrop": try await t.say(first,rest); await hands(); try await drop()
    case "handsAfter","markerHands","escapeHands": try await t.say(first,rest); await hands()
    case "delegationFirst": t.delegate("live"); try await t.drain(); try await t.say(first,rest)
    case "delegationEarly": try await t.say(first,rest); await s.pass(500); t.delegate("live"); try await t.drain()
    case "twoCards":
        try await w.turn("live"," Make it Rae."); try await w.edit(to:"Rae"); try await t.look("ready"); try await card(); before = s.requests.count
        try await t.say(first,rest)
    case "twoRecoveries":
        try await t.say(" Make it Rae."); await s.pass(4500)
        try await w.edit(to:"Rae"); try await t.look("ready"); try await card(); before = s.requests.count
        try await t.say(first,rest)
    case "afterRecovery":
        try await t.say(" Hold on."); await s.pass(4500); #expect(s.requests.count == before + 1); before += 1
        try await t.say(first,rest)
    case "drop","renewal","escapeDrop": try await t.say(first,rest); await s.pass(500); try await drop()
    case "dropLater": try await drop(); before = s.requests.count; try await t.say(first,rest)
    case "dropHands": try await t.say(first,rest); try await touch(); try await drop()
    case "answeredThenLost":
        // The first words were answered. The next response was cut off by the user's hands and never ends.
        t.delegate("one"); try await t.look("one"); try await w.answer("Okay."); try await t.loop.submit("Check the page.")
        t.brain.onResumeSpeech = { [unowned t] in t.loop.resume(control:.voice) }    // As the session wires it.
        t.created("lost"); try await t.drain(); await hands(); await s.pass(7000); before = s.requests.count
        try await t.say(first,rest)
    case "parts": try await t.say(first); await s.pass(1500); try await t.say(rest)
    default: try await t.say(first,rest)
    }
    await s.pass(7000)
    let live = ["delegationEarly","delegationFirst"].contains(route)
    let asked = Array(s.requests.dropFirst(before))
    #expect(asked.count == (live ? 0 : 1),"\(asked.count)")
    if !live {
        #expect(asked.last?.contains("Send it") == true && asked.last?.contains("to Rae instead.") == true,"\(asked.last?.suffix(900) ?? "")")
    }
    #expect(w.box.posts.isEmpty && s.seconds().count == (["twoCards","twoRecoveries"].contains(route) ? 2 : 1) && s.alive)
    // One answer. A delegation that comes after the request may not add a second.
    let answers = t.answers.count
    if route.hasPrefix("delegationLate") {
        if route.hasSuffix("Hands") { await hands(); await s.pass(3000) }
        t.delegate("live"); try await t.drain()
    }
    if route == "afterRecovery" { t.created("old"); t.line.emit(["type":"response.completed","response":["id":"old"]]) }
    t.created(live ? "live" : "ours")
    for id in route.hasPrefix("delegationLate") ? ["ours","live"] : [live ? "live" : "ours"] {
        if id == "live", !live { t.created(id) }
        t.line.emit(["type":"response.output_text.done","response_id":id,"text":"To Rae?"])
        t.line.emit(["type":"response.completed","response":["id":id]])
        try await t.drain()
    }
    #expect(t.answers.count == answers + 1,"\(t.answers)")
    await s.pass(7000)
    // The connection ended before their answer, or their first response was dropped. Then a reply in text only
    // brings one reminder, and the reply to that ends it.
    let reminded = ["drop","escapeDrop","dropHands","handsDrop","renewal","afterRecovery"].contains(route)
    #expect(s.requests.count - before - asked.count == (reminded || route == "delegationLateHands" ? 1 : 0))
    #expect((s.requests.last?.contains(LiveBrain.reminderNote.prefix(60)) == true) == reminded)
    if reminded {
        let requests = s.requests.count
        try await w.answer("To Rae?"); await s.pass(7000)
        #expect(s.requests.count == requests)
    }
    #expect(w.box.posts.isEmpty && s.alive)
    await t.finish()
}

// The live order: the user stops the card and speaks, the user touches the Mac and keeps
// talking, the history is renewed, and then the model proposes a repeat with no body.
// saidBeforeLoss, owed: the request came before the loss and is served after it. noWords: the user said
// nothing more. In every order the first proposal opens one card and silence sends it once.
@MainActor @Test(arguments:["delegated","delegatedTouched","delegatedAssistant","owed","owedTouched","noWords","saidBeforeLoss",
                            "owedLater","owedTouchedLater","saidBeforeLossLater"],["renewal","drop"])
func repeatAfterInterruptionAndReconnect(route: String, loss: String) async throws {
    let s = Stage(), w = s.w, t = s.t
    defer { t.loop.stop(); s.app.detach() }
    try await s.start()
    _ = try await s.propose { await s.escape(); try await t.say("Wait.") }
    #expect(s.alive && w.box.posts.isEmpty)
    if route.hasSuffix("Later") { await s.pass(3000) }
    if route.contains("Touched") { await s.pass(250); _ = try t.brain.pause(); await s.pass(400); t.brain.resume() }
    if route != "noWords" { try await t.say(" Send it again."); await s.pass(500) }
    let count = t.lines.count
    if loss == "renewal" { t.line.emit(["type":"error","error":["message":"Backend response input history is limited to 128 items."]]) }
    else { t.line.close(); try await t.until("gap") { t.log.count("connection_ended") == count }; t.clock.advance(.seconds(count)) }
    try await t.until("connection") { t.lines.count == count + 1 }
    t.line.emit(["type":"session.started"])
    try await t.until("started") { t.line.frames >= 1 }
    try await t.drain()
    if route.hasPrefix("delegated") { try await w.turn("again","Please send it again.") }     // Looks as well.
    else {
        // Live can delegate with no new words. Tandem drops that response and, after the quiet, asks by itself, once.
        if !route.hasPrefix("owed") { t.delegate("idle"); try await t.look("idle") }
        await s.pass(7000)
        #expect(t.line.owed == 1,"\(t.line.creates) requests on the new connection")
        try await t.look("again")
    }
    #expect(t.line.owed > 0,"the look was lost and nobody asks again")
    let frame = "f_\(t.line.frames)", cards = s.panel.begun.count
    w.bridge.record(id:frame,mapping:Mapping(shotW:100,shotH:100,display:w.screen))
    let packet = #"{"frame_id":"\#(frame)","commands":[{"do":"click","x":60,"y":30}],"effect":"external","send":{"kind":"repeat","authority":"ordinary","window_only":false,"recipient":"Robin"}}"#
    let job = Task { @MainActor in try await t.plain("retry",arguments:packet) }
    for _ in 0..<3000 where s.panel.begun.count == cards { await Task.yield() }
    let shown = s.panel.begun.count > cards
    if shown { await s.silence() }
    try await job.value
    let reasons = t.log.rows.filter { $0["type"] as? String == "review_validated" }.map { "\($0["reason"] ?? "ok")" }
    let refused = t.log.rows.filter { $0["type"] as? String == "timer_refused" }.map { "\($0)" }
    print("PROBE \(route) \(loss): new card \(shown), posts \(w.box.posts.count), denial \(t.loop.denialStanding), reasons \(reasons) \(refused)")
    #expect(shown && w.box.posts == [["Robin","Hello"]] && s.seconds() == [5,5] && s.alive)
    await t.finish()
}
