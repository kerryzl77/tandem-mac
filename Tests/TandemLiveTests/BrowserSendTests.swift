import ApplicationServices
import ClockSupport
import CoreVideo
import Foundation
import Testing
@testable import TandemCapture
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

#if DEBUG
// Sends from pages that never stop repainting. The page is drawn into real
// capture buffers. Every picture differs somewhere far from the draft, and
// the cursor blinks. The receiver counts what reached it.
private enum Site: String, CaseIterable, CustomTestStringConvertible {
    case mail, chat, assistant
    var testDescription: String { rawValue }
}
private enum When: String, CaseIterable, CustomTestStringConvertible {
    case card, dispatch, press
    var testDescription: String { rawValue }
}

@MainActor private final class Page: EventPoster, SessionClock {
    struct Receipt: Equatable { var kind:String, to:String, body:String, files:[String] }
    let site: Site
    var now = ContinuousClock.now
    private let began = ContinuousClock.now
    let capture = Capture()
    var display = DisplayGeometry(id:1,x:0,y:0,widthPt:1024,heightPt:640,scale:2)
    let pane = CGRect(x:100,y:100,width:600,height:400), editorBox = CGRect(x:120,y:300,width:400,height:120)
    let home = CGRect(x:600,y:440,width:80,height:30)
    let window = AXUIElementCreateApplication(9_001), otherWindow = AXUIElementCreateApplication(9_002)
    let field = AXUIElementCreateApplication(9_003), search = AXUIElementCreateApplication(9_004)
    let send = AXUIElementCreateApplication(9_005), other = AXUIElementCreateApplication(9_006)
    let toField = AXUIElementCreateApplication(9_007)

    var busy = true                    // Something unrelated repaints in every picture.
    var pictures = 0
    // The page.
    var to = "Robin", body = "Hello", files = [String]()
    var control: AXUIElement, name: String, button: CGRect
    var windowNumber = 4, keyWindow: AXUIElement, front: pid_t = 77
    var readableTo = false             // The mail page shows its recipient as text.
    var elsewhere = false              // Focus left the message for a search box.
    var covered = false                // An overlay sits on the button.
    var hovering = false
    var inner: String?
    var receipts = [Receipt](), refused = [String]()
    var beforePress: (() -> Void)?     // Once, after every earlier check and before those at the press.

    init(_ site:Site) {
        self.site = site
        control = send
        name = site == .assistant ? "" : "Send"
        button = home
        keyWindow = window
        capture.snapshot = { [unowned self] in
            now += .milliseconds(16)
            return (render(),mach_absolute_time())
        }
    }
    func sleep(until deadline:ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        if deadline > now { now = deadline }
        await Task.yield()
    }

    var app: String { ["mail":"Browser","chat":"Courier","assistant":"Helper"][site.rawValue]! }
    var title: String { ["mail":"Compose","chat":"Team","assistant":"New task"][site.rawValue]! }
    // Only the chat names its recipient on the message box.
    var focus: ToolBridge.Focus {
        if elsewhere { return ("AXTextField","Search",title) }
        return ("AXTextArea",["mail":"Message Body","chat":"Message " + to,"assistant":"Ask for changes"][site.rawValue]!,title)
    }

    func render() -> CVPixelBuffer {
        pictures += 1
        var output: CVPixelBuffer?
        CVPixelBufferCreate(nil,capture.width,capture.height,kCVPixelFormatType_32BGRA,nil,&output)
        let buffer = output!
        CVPixelBufferLockBaseAddress(buffer,[])
        defer { CVPixelBufferUnlockBaseAddress(buffer,[]) }
        let base = CVPixelBufferGetBaseAddress(buffer)!, stride = CVPixelBufferGetBytesPerRow(buffer)
        memset(base,0,stride * capture.height)
        func fill(_ rect:CGRect, _ value:Int) {
            for row in Int(rect.minY)..<Int(rect.maxY) { memset(base + row*stride + Int(rect.minX)*4,Int32(value),Int(rect.width)*4) }
        }
        fill(button,(control == send && name != "Archive" ? 120 : 60) + (hovering ? 20 : 0))
        if covered { fill(home.insetBy(dx:-20,dy:-20),200) }
        fill(CGRect(x:120,y:130,width:200,height:16),40 + to.utf8.reduce(0) { ($0 + Int($1)) % 150 })
        fill(CGRect(x:120,y:310,width:60,height:16),40 + body.utf8.reduce(0) { ($0 + Int($1)) % 150 })
        if !elsewhere, busy, Int((now - began) / .milliseconds(500)).isMultiple(of:2) { fill(CGRect(x:200,y:320,width:2,height:18),255) }
        // Three bytes of a counter, so that no two pictures are ever equal.
        if busy { for n in 0..<3 { fill(CGRect(x:400 + n*10,y:110,width:10,height:10),(pictures >> (n*8)) & 255) } }
        return buffer
    }

    func post(_ event:OSEvent) {
        switch event.kind {
        case .mouseMove:
            // The pointer restyles the button it reaches.
            if let x = event.x, let y = event.y, button.contains(CGPoint(x:x,y:y)) { hovering = true }
            capture.receive(render(),time:mach_absolute_time())
        case .mouseDown: receipts.append(.init(kind:"click",to:to,body:body,files:files))
        case .keyDown where event.keyCode == 36 || event.key == "return":
            receipts.append(.init(kind:"return",to:to,body:body,files:files))
        case .keyDown: receipts.append(.init(kind:"other",to:to,body:body,files:files))
        default: break
        }
    }
}

@MainActor private final class Journey {
    let page: Page, t: Talk
    private(set) var bridge: ToolBridge!
    var cards = [String](), timers = [Bool](), approvals = 0
    var onCard: (() -> Void)?          // Once, while the card is up.
    var beforeRun: (() -> Void)?       // Once, after approval.
    private var calls = 0

    init(_ site:Site) {
        page = Page(site)
        t = Talk(poster:page)
        t.loop.describeConfirmation = true
        let page = page
        t.loop.activeWindow = { page.keyWindow }
        bridge = ToolBridge(executor:t.reviewExecutor,layout:{ [page.display] },front:{ page.front },appName:{ page.app },
            targetAt:{ point in
                if page.covered { return ClickTarget(app:"Notice",window:"Notice",role:"AXGroup",label:"",windowID:9) }
                guard page.button.contains(point) else {
                    return ClickTarget(app:page.app,window:page.title,role:"AXTextArea",label:page.focus.label,windowID:page.windowNumber)
                }
                return ClickTarget(app:page.app,window:page.title,role:page.inner == nil ? "AXButton" : page.inner!,label:page.inner == nil ? page.name : "",windowID:page.windowNumber)
            },messageField:{ _ in !page.elsewhere },focus:{ page.focus },
            draft:{ page.elsewhere ? "" : page.body },
            validate:{ event in
                guard event.kind == .mouseDown || event.kind == .keyDown, let hook = page.beforePress else { return }
                page.beforePress = nil
                hook()
            })
        bridge.readActivation = { point,_ in
            guard let point else { return .init(window:page.keyWindow) }
            return !page.covered && page.button.contains(point)
                ? .init(window:page.keyWindow,control:page.control,label:page.name.isEmpty ? nil : page.name) : .init(window:page.keyWindow)
        }
        bridge.readAttachments = { page.files.map { .init(label:$0,fileName:$0) } }
        // Chips are usually no text field, so readForm finds nothing. Some mail pages can be read.
        bridge.readForm = { page.site == .mail && page.readableTo ? (.init(field:page.toField,shown:page.to),page.body) : nil }
        bridge.readEditor = {
            .init(field:page.elsewhere ? page.search : page.field,window:page.keyWindow,title:page.title,document:"thread")
        }
        CursorHooks.install(bridge,refused:{ page.refused.append($0) })
    }

    func start(_ request:String = "Send Robin: Hello") async throws {
        try await t.start()
        t.line.legacyActions = false
        t.loop.enableTakeover(t.brain,bridge:bridge)
        // A silent user. The countdown reaches its end.
        t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned self] card in
            cards.append(card)
            timers.append(t.loop.timedReview && t.loop.reviewSeconds == 5)
            #expect(page.receipts.count == approvals)
            t.clock.advance(.seconds(t.loop.reviewSeconds))
            page.now += .seconds(5)
            stream()
            t.loop.reviewSource = "countdown"
            if let hook = onCard { onCard = nil; hook() }
            return true
        }
        t.dispatch = { [unowned self] act,approved in
            if let held = t.loop.guardEffect(act,approved:approved) { return held }
            let ticket = t.reviewExecutor.generation
            if approved, let hook = beforeRun { beforeRun = nil; hook() }
            let result = await bridge.run(act,ticket:ticket,confirmed:approved)
            t.loop.effectFinished(result)
            if approved, result.results == [.ok] { approvals += 1 }
            return result
        }
        try await t.loop.submit(request)
        try await t.look("inspect")
    }

    // The model sees one picture and proposes the send, by the button or by Return.
    func propose(key:Bool, changedSincePicture:(() -> Void)? = nil) async throws {
        calls += 1
        let id = "f_\(t.line.frames)"
        page.hovering = false
        page.capture.receive(page.render(),time:mach_absolute_time())
        let frame = FrameRecord(id:id,mapping:Mapping(shotW:1024,shotH:640,display:page.display),layout:[page.display])
        CursorHooks.show(frame,bridge)
        page.now += .seconds(3)        // The model takes a while.
        changedSincePicture?()
        stream()
        let command:Object = key ? ["do":"key","chord":"return"] : ["do":"click","x":640,"y":455]
        let packet:Object = ["frame_id":id,"commands":[command],"effect":"external","send":[
            "kind":page.site == .assistant ? "assistant" : "message","authority":"ordinary","window_only":false,
            "recipient":page.site == .assistant ? page.app : page.to,"body":page.body] as Object]
        try await t.plain("act\(calls)",arguments:String(decoding:JSONSerialization.data(withJSONObject:packet),as:UTF8.self))
    }
    // The live stream delivers a picture for every repaint.
    func stream() { page.capture.receive(page.render(),time:mach_absolute_time()) }
    func answer(_ text:String) async throws {
        let before = t.answers.count, rejected = t.line.count("completion_rejected")
        for _ in 0..<3 where t.answers.count == before {
            calls += 1
            let seen = t.line.count("completion_rejected")
            t.created("say\(calls)")
            t.line.emit(["type":"response.output_text.done","response_id":"say\(calls)","text":text])
            t.line.emit(["type":"response.completed","response":["id":"say\(calls)"]])
            try await t.until("answer or check") { t.answers.count > before || t.line.count("completion_rejected") > max(seen,rejected) }
            try await t.drain()
        }
        try #require(t.answers.count == before + 1)
    }
    // The conversation goes on: another request, another message, its own card and one press.
    func nextRequestSends(key:Bool) async throws {
        let shown = cards.count, sent = page.receipts.count
        page.beforePress = nil; onCard = nil; beforeRun = nil
        try await t.look("after\(calls)")
        try await answer("Done.")
        page.control = page.send; page.name = page.site == .assistant ? "" : "Send"; page.button = page.home
        page.windowNumber = 4; page.keyWindow = page.window; page.front = 77
        page.elsewhere = false; page.covered = false; page.files = []
        page.to = "Alex"; page.body = "Lunch on Friday?"
        try await t.loop.submit("Send Alex: Lunch on Friday?")
        try await t.look("next\(calls)")
        try await propose(key:key)
        #expect(cards.count == shown + 1, "\(page.refused) \(verdict)")
        #expect(timers.last == true)
        #expect(page.receipts.count == sent + 1)
        #expect(page.receipts.last == .init(kind:key ? "return" : "click",to:"Alex",body:"Lunch on Friday?",files:[]))
    }
    var verdict: String { t.line.sent.last { ($0["item"] as? Object)?["type"] as? String == "function_call_output" }.map { String(describing:$0) } ?? "" }
}

// Something far away repaints in every picture, before the card, after it, at dispatch and at the press.
@MainActor @Test(arguments:Site.allCases,[false,true])
private func browserSendSurvivesUnrelatedRepaint(site:Site,key:Bool) async throws {
    let j = Journey(site), page = j.page
    defer { j.t.loop.stop() }
    try await j.start()
    try await j.propose(key:key)
    #expect(j.cards.count == 1 && j.timers == [true], "\(page.refused) \(j.verdict)")
    #expect(page.receipts == [.init(kind:key ? "return" : "click",to:"Robin",body:"Hello",files:[])])
    #expect(page.refused.isEmpty)
    // The model sends the same message once more. That is another card, and one press for it.
    try await j.t.look("receipt")
    try await j.propose(key:key)
    #expect(page.receipts.count == 2 && j.cards.count == 2 && j.timers == [true,true])
    try await j.nextRequestSends(key:key)
    await j.t.finish()
}

// The same journey on a page that holds still. It passed before and must keep passing.
@MainActor @Test(arguments:Site.allCases,[false,true])
private func browserSendOnAStillPage(site:Site,key:Bool) async throws {
    let j = Journey(site)
    defer { j.t.loop.stop() }
    j.page.busy = false
    try await j.start()
    try await j.propose(key:key)
    #expect(j.cards.count == 1 && j.page.receipts.count == 1, "\(j.page.refused) \(j.verdict)")
    try await j.nextRequestSends(key:key)
    await j.t.finish()
}

private enum Change: String, CaseIterable, CustomTestStringConvertible {
    case swapped, renamed, moved, otherWindow, overlay, recipient, draft, file, focus, app, display, input, escape
    var testDescription: String { rawValue }
    // What can be seen on each route. The assistant shows no recipient.
    func applies(_ site:Site, key:Bool) -> Bool {
        switch self {
        case .swapped, .renamed, .moved, .overlay: !key
        case .recipient: site != .assistant
        default: true
        }
    }
}

// One real change under a running card, after approval, or just before the press. A changed display and
// the user's own input stop it. Any other change, another app in front too, goes through and presses once.
@MainActor @Test(arguments:[true,false],Change.allCases)
private func browserSendStopsForARealChange(busy:Bool,change:Change) async throws {
    for site in Site.allCases { for key in [false,true] where change.applies(site,key:key) { for when in When.allCases {
        let j = Journey(site), page = j.page
        let note:Comment = "\(site) key=\(key) \(when)"
        page.busy = busy
        page.readableTo = change == .recipient
        try await j.start()
        let act = { [unowned j] in
            switch change {
            case .swapped: page.control = page.other; page.name = "Archive"
            case .renamed: page.name = "Archive"
            case .moved: page.button = page.home.offsetBy(dx:-200,dy:0)
            case .otherWindow: page.windowNumber = 8; page.keyWindow = page.otherWindow
            case .overlay: page.covered = true
            case .recipient: page.to = "Riley"
            case .draft: page.body = "Hello, and one more thing"
            case .file: page.files = ["other.pdf"]
            case .focus: page.elsewhere = true
            case .app: page.front = 78
            case .display: page.display.scale = 1
            case .input: j.t.reviewExecutor.observe(ObservedInput(kind:.keyDown,keyCode:0,time:1))
            case .escape:
                // The card takes the key while it is open. Later the key is ordinary user input.
                j.t.reviewExecutor.panelInput = { _ in when == .card }
                j.t.reviewExecutor.observe(ObservedInput(kind:.keyDown,keyCode:53,time:1))
                j.t.reviewExecutor.panelInput = nil
            }
            page.capture.receive(page.render(),time:mach_absolute_time())
        }
        switch when {
        case .card: j.onCard = act
        case .dispatch: j.beforeRun = act
        case .press: page.beforePress = act
        }
        // Input outside the card ends this harness's session, which has no takeover loop.
        if change == .input || (change == .escape && when != .card) { try? await j.propose(key:key) }
        else { try await j.propose(key:key) }            // Throws if the session died.
        #expect(j.cards.count == 1,note)                 // Otherwise the case proves nothing.
        let sent = [.display,.input,.escape].contains(change) ? 0 : 1
        #expect(page.receipts.count == sent,note)
        // The page going back to how it was does not revive the approval.
        page.control = page.send; page.name = site == .assistant ? "" : "Send"; page.button = page.home
        page.windowNumber = 4; page.keyWindow = page.window; page.front = 77; page.elsewhere = false; page.covered = false
        page.display.scale = 2; page.to = "Robin"; page.body = "Hello"; page.files = []
        let command:Command = key ? .key(["return"]) : .click(x:640,y:455,button:.left,count:1)
        #expect(await j.bridge.run(Act(frameID:"f_\(j.t.line.frames)",commands:[command]),confirmed:true).results != [.ok],note)
        #expect(page.receipts.count == sent,note)
        await j.t.finish()
    } } }
}

// The 7 becomes a 9 with its element, place and window. Before the card and under it the press still
// goes out once, exactly five seconds after the card opened. Nothing else takes time or a picture.
@MainActor @Test(arguments:[false,true],["picture","card","dispatch","press","stop"])
private func aSwappedButtonIsPressedAfterExactlyFiveSeconds(key:Bool,when:String) async throws {
    for site in Site.allCases {
        let j = Journey(site), page = j.page, t = j.t
        try await j.start()
        var opened: ContinuousClock.Instant?, pressed: ContinuousClock.Instant?, stills = 0, before = 0
        let still = try #require(page.capture.snapshot)
        page.capture.snapshot = { stills += 1; return still() }
        let swap = { [unowned page] in
            page.control = page.other; page.name = "9"; page.button = page.home.offsetBy(dx:-30,dy:0)
            page.windowNumber = 8; page.keyWindow = page.otherWindow
        }
        page.beforePress = { [unowned t] in pressed = t.clock.now; if when == "press" { swap() } }
        j.onCard = { [unowned t] in
            opened = t.clock.now - .seconds(5); before = stills          // The harness has let five seconds pass.
            if when == "card" { swap() }
            if when == "stop" { t.reviewExecutor.cancelBatch() }
        }
        if when == "dispatch" { j.beforeRun = swap }
        if when == "stop" { try? await j.propose(key:key) }
        else { try await j.propose(key:key) { if when == "picture" { swap() } } }
        #expect(j.cards.count == 1 && j.timers == [true],"\(site) \(page.refused)")
        #expect(page.receipts.count == (when == "stop" ? 0 : 1),"\(site) \(page.refused)")
        if when == "stop" { #expect(pressed == nil) }
        else {
            #expect(t.loop.reviewSeconds == 5 && opened != nil && pressed == opened.map { $0 + .seconds(5) })
            #expect(stills == before && page.refused.isEmpty)
        }
        await t.finish()
    }
}

// The button changed between the model's picture and its proposal. The card names what the click
// reaches now, and the user can stop it.
@MainActor @Test(arguments:[true,false],[Change.swapped,.moved,.overlay])
private func browserSendNeedsTheButtonTheModelSaw(busy:Bool,change:Change) async throws {
    for site in Site.allCases {
        let j = Journey(site), page = j.page
        page.busy = busy
        try await j.start()
        try await j.propose(key:false) {
            switch change {
            case .swapped: page.control = page.other; page.name = "Archive"
            case .moved: page.button = page.home.offsetBy(dx:-200,dy:0)
            default: page.covered = true
            }
            page.capture.receive(page.render(),time:mach_absolute_time())
        }
        #expect(j.cards.count == 1 && page.receipts.count == 1,"\(site) \(page.refused)")
        if change != .moved { #expect(j.cards.allSatisfy { $0.contains(change == .swapped ? "Archive" : "Notice") },"\(j.cards)") }
        await j.t.finish()
    }
}

// A stable editor can report a child AXWindow while the app reports the host.
// A change in button highlight can precede the review, even on a still page.
@MainActor @Test(arguments:Site.allCases,[true,false])
private func ordinarySendAcrossViewChanges(site:Site,key:Bool) async throws {
    let j = Journey(site), page = j.page
    defer { j.t.loop.stop() }
    page.busy = false
    if key {
        j.bridge.readActivation = { _,_ in .init(window:page.otherWindow) }
        j.bridge.readEditor = { .init(field:page.field,window:page.otherWindow,title:page.title,document:"thread") }
    }
    try await j.start("Please deliver Hello to Robin.")
    try await j.propose(key:key) { if !key { page.hovering = true } }
    #expect(j.timers == [true], "refused=\(page.refused) key=\(key)")
    #expect(page.receipts == [.init(kind:key ? "return" : "click",to:"Robin",body:"Hello",files:[])])
    guard page.receipts.count == 1 else { return }
    try await j.nextRequestSends(key:key)
    await j.t.finish()
}

@MainActor @Test(arguments:Site.allCases,[false,true])
private func differingFocusMustNotSend(site:Site,missing:Bool) async throws {
    let j = Journey(site), page = j.page
    defer { j.t.loop.stop() }
    j.bridge.readActivation = { _,_ in .init(window:page.otherWindow) }
    j.bridge.readEditor = { .init(field:page.field,window:page.otherWindow,title:page.title,document:"thread") }
    try await j.start()
    try await j.propose(key:true)
    // Windows that accessibility reports differently hold nothing: one card, one press.
    #expect(j.cards.count == 1 && page.receipts.count == 1)
    j.bridge.readActivation = { _,_ in .init(window:page.keyWindow) }
    j.bridge.readEditor = { .init(field:page.field,window:page.keyWindow,title:page.title,document:"thread") }
    try await j.nextRequestSends(key:true)
    await j.t.finish()
}

// A highlight on the send control itself. A click can land on an icon inside the button.
@MainActor @Test(arguments:["AXImage","AXGroup","Send","Send now","Send prompt","Submit","Reply all","Post","Archive"])
private func highlightedSendStillOpensItsCard(name:String) async throws {
    let j = Journey(.mail), page = j.page
    defer { j.t.loop.stop() }
    page.busy = false
    if name.hasPrefix("AX") { page.inner = name } else { page.name = name }
    try await j.start(); try await j.propose(key:false) { page.hovering = true }
    #expect(j.timers == [true] && page.receipts.count == 1,"\(page.refused)")
    await j.t.finish()
}
#endif
