import ApplicationServices
import CoreVideo
import Foundation
import Testing
@testable import TandemCapture
@testable import TandemCore
@testable import TandemInput

#if DEBUG
// A picture never vetoes input. Each window repaints under the pointer, around it and inside
// the very control, while the app, the window and the control stay the same.
private enum App: String, CaseIterable, CustomTestStringConvertible {
    case muse, claude
    var testDescription: String { rawValue }
}

@MainActor private final class Chat: EventPoster {
    let app: App
    let capture = Capture()
    var display = DisplayGeometry(id:1,x:0,y:0,widthPt:1024,heightPt:640,scale:2)
    let pane = CGRect(x:100,y:100,width:600,height:400)
    let box = CGRect(x:120,y:300,width:400,height:120), button = CGRect(x:600,y:440,width:80,height:30)
    let window = AXUIElementCreateApplication(8_001), field = AXUIElementCreateApplication(8_002)
    let send = AXUIElementCreateApplication(8_003), other = AXUIElementCreateApplication(8_004)
    var front: pid_t = 77, number = 4, keyWindow: AXUIElement
    var control: AXUIElement?          // Under the pointer. Nil for a surface that exposes no control.
    var text = "", focused = false, name = "Send"
    var shade: UInt8 = 0, tick = 0     // The control's own highlight, and motion around it.
    var stillFails = false
    var receipts = [String](), refused = [String](), stills = 0
    var onMove: (() -> Void)?, onKey: (() -> Void)?
    lazy var bridge = make()

    init(_ app:App) {
        self.app = app
        keyWindow = window
        control = field
        capture.snapshot = { [unowned self] in
            stills += 1
            if !stillFails { tick += 1 }
            return (render(),stillFails ? nil : mach_absolute_time())
        }
    }

    func render() -> CVPixelBuffer {
        var output: CVPixelBuffer?
        CVPixelBufferCreate(nil,capture.width,capture.height,kCVPixelFormatType_32BGRA,nil,&output)
        let buffer = output!
        CVPixelBufferLockBaseAddress(buffer,[])
        defer { CVPixelBufferUnlockBaseAddress(buffer,[]) }
        let base = CVPixelBufferGetBaseAddress(buffer)!, stride = CVPixelBufferGetBytesPerRow(buffer)
        memset(base,Int32(tick % 200),stride * capture.height)
        for rect in [box,button] {
            for row in Int(rect.minY)..<Int(rect.maxY) { memset(base + row*stride + Int(rect.minX)*4,Int32(shade),Int(rect.width)*4) }
        }
        return buffer
    }
    // The highlight, the placeholder and the page around them all change.
    func repaint() {
        shade &+= 17; tick += 1
        capture.receive(render(),time:mach_absolute_time())
    }
    func post(_ event:OSEvent) {
        switch event.kind {
        case .mouseMove: repaint(); onMove?()
        case .mouseDown:
            receipts.append("click")
            if control == field { focused = true }
        case .scroll: receipts.append("scroll")
        case .keyDown:
            if let typed = event.text { text += typed; receipts.append(typed) } else { receipts.append(event.key ?? "") }
        default: break
        }
    }
    // Muse exposes a bare editor group. Claude exposes a labeled text area.
    var editorRole: String { app == .muse ? "AXTextField" : "AXTextArea" }
    private func make() -> ToolBridge {
        let bridge = ToolBridge(executor:Executor(testSink:self),layout:{ [self.display] },front:{ self.front },
            appName:{ self.app.rawValue },targetAt:{ _ in
                ClickTarget(app:self.app.rawValue,window:"New chat",
                            role:self.control == nil ? "AXGroup" : self.control == self.field ? self.editorRole : "AXButton",
                            label:self.control == nil || self.control == self.field ? "" : self.name,windowID:self.number)
            },messageField:{ $0 == nil ? self.focused : self.control == self.field },
            focus:{ self.focused ? (self.editorRole,self.app == .muse ? "" : "Write your prompt","New chat") : ("AXWebArea","","New chat") },
            draft:{ self.text },
            validate:{ if $0.kind == .keyDown { self.repaint(); self.onKey?() } })
        bridge.readActivation = { _,_ in
            guard let control = self.control, control != self.field else { return .init(window:self.keyWindow) }
            return .init(window:self.keyWindow,control:control,label:self.name)
        }
        CursorHooks.install(bridge,refused:{ self.refused.append($0) })
        return bridge
    }
    func show(_ id:String) {
        repaint()
        CursorHooks.show(FrameRecord(id:id,mapping:Mapping(shotW:1024,shotH:640,display:display),layout:[display]),bridge)
    }
}
private let boxClick = Command.click(x:300,y:360,button:.left,count:1), buttonClick = Command.click(x:640,y:455,button:.left,count:1)

@MainActor private func external(_ id:String, _ command:[String:Any], effect:String = "external") throws -> Act {
    try JSONDecoder().decode(Act.self,from:JSONSerialization.data(withJSONObject:["effect":effect,"commands":[command],"frame_id":id]))
}

// The live failure: three batches in a row clicked the message box and typed. All were refused.
@MainActor @Test(arguments:App.allCases)
private func repaintedEditorTakesClickAndText(app:App) async throws {
    let page = Chat(app)
    for (n,word) in ["one ","two ","three"].enumerated() {
        page.show("f\(n)")
        page.repaint()
        let result = await page.bridge.run(Act(frameID:"f\(n)",commands:[boxClick,.type(word)]))
        #expect(result.results == [.ok,.ok],"\(page.refused)")
    }
    #expect(page.text == "one two three" && page.receipts.filter { $0 == "click" }.count == 3)
    #expect(page.refused.isEmpty)
}

// Three sends in a row. Each reaches its card and presses once.
@MainActor @Test(arguments:App.allCases,[false,true])
private func repaintedSendReachesItsCard(app:App,key:Bool) async throws {
    let page = Chat(app)
    page.focused = true
    if !key { page.control = page.send }
    for n in 0..<3 {
        page.text = "message \(n)"
        page.show("f\(n)")
        page.repaint()
        let act = try external("f\(n)",key ? ["do":"key","chord":"return"] : ["do":"click","x":640,"y":455])
        var cards = 0
        let review = await page.bridge.review(act,inspectMessage:true) { _,_ in cards += 1; page.repaint(); return true }
        #expect(cards == 1 && review == .approved,"\(page.refused)")
        page.repaint()
        #expect(await page.bridge.run(act,confirmed:true).results == [.ok],"\(page.refused)")
        #expect(await page.bridge.run(act,confirmed:true).results == [.stale])
    }
    #expect(page.receipts == Array(repeating:key ? "return" : "click",count:3) && page.refused.isEmpty)
}

// Every other route, with the picture changed at the frame, at dispatch and at the press.
@MainActor @Test(arguments:["opaque","opaqueCard","scroll","type","shortcut","again","failedStill","payment","deletion"])
func aRepaintNeverStopsInput(route:String) async throws {
    let page = Chat(.muse)
    page.stillFails = route == "failedStill"
    var commands = [buttonClick], card: Act?
    page.control = page.other; page.name = "More"
    switch route {
    case "opaque": page.control = nil
    case "opaqueCard": page.control = nil; card = try external("a",["do":"click","x":640,"y":455])
    case "scroll": commands = [.scroll(x:300,y:360,dx:0,dy:40)]
    case "type": page.focused = true; commands = [.type("hi")]
    case "shortcut": commands = [.key(["cmd","a"])]
    case "payment","deletion":
        page.name = route == "payment" ? "Pay" : "Delete"
        card = try external("a",["do":"click","x":640,"y":455],effect:route)
    default: break
    }
    page.show("a")
    page.repaint()
    if let card {
        #expect(await page.bridge.review(card,inspectMessage:true) { _,_ in page.repaint(); return true } == .approved,"\(page.refused)")
        page.repaint()
        #expect(await page.bridge.run(card,confirmed:true).results == [.ok],"\(page.refused)")
    } else {
        #expect(await page.bridge.run(Act(frameID:"a",commands:commands)).results == [.ok],"\(page.refused)")
        if route == "again" {
            // The same control once more, on a picture taken before the first press had shown its effect.
            page.show("b")
            page.repaint()
            #expect(await page.bridge.run(Act(frameID:"b",commands:commands)).results == [.ok],"\(page.refused)")
        }
    }
    #expect(page.receipts == ["scroll":["scroll"],"type":["h","i"],"shortcut":["cmd","a"],"again":["click","click"]][route] ?? ["click"])
    #expect(page.refused.isEmpty)
}

private enum Receiver: String, CaseIterable, CustomTestStringConvertible {
    case front, window, control, frame, display, layout
    var testDescription: String { rawValue }
}

// What stops input: a changed display or layout. Another app in front, another window or control under
// the same point and a newer picture do not: the input goes out once.
@MainActor @Test(arguments:["click","clickType","opaque","scroll","type","shortcut","again","card","cardKey"],Receiver.allCases)
private func onlyTheDisplayStopsInput(route:String,change:Receiver) async throws {
    let page = Chat(.claude)
    let key = ["type","shortcut","cardKey"].contains(route), pointer = !key && route != "scroll"
    let stops = change == .display || change == .layout
    page.focused = key
    page.control = route == "opaque" ? nil : route == "clickType" ? page.field : page.send
    page.name = "More"
    var act = Act(frameID:"a",commands:route == "clickType" ? [boxClick,.type("x")] : route == "scroll" ? [.scroll(x:300,y:360,dx:0,dy:40)]
                  : route == "type" ? [.type("x")] : route == "shortcut" ? [.key(["cmd","a"])] : [buttonClick])
    if route == "card" || route == "cardKey" { act = try external("a",route == "card" ? ["do":"click","x":640,"y":455] : ["do":"key","chord":"return"]) }
    if route != "card" && route != "cardKey" { page.control = page.control == page.send ? page.other : page.control }
    page.show("a")
    if route == "again" {
        #expect(await page.bridge.run(act).results == [.ok])
        page.show("b")
        act = Act(frameID:"b",commands:act.commands)
    }
    let posted = page.receipts.count
    let swap = { @MainActor in
        switch change {
        case .front: page.front = 90
        case .window: page.number = 9; page.keyWindow = page.other
        case .control: page.control = page.window
        case .frame: page.bridge.record(id:"newer",mapping:Mapping(shotW:1024,shotH:640,display:page.display))
        case .display: page.display.scale = 1
        case .layout: page.display.x = 40
        }
    }
    if route == "card" || route == "cardKey" {
        let review = await page.bridge.review(act,inspectMessage:true) { _,_ in swap(); return true }
        #expect((review == .approved) == !stops)
        #expect(await page.bridge.run(act,confirmed:true).results == [stops ? .stale : .ok])
        #expect(await page.bridge.run(act,confirmed:true).results == [.stale])
    } else {
        // Under the pointer or at the key itself where there is one, else before the batch.
        if pointer { page.onMove = { page.onMove = nil; swap() } } else { swap() }
        let result = await page.bridge.run(act)
        #expect(result.results.allSatisfy { ($0 == .ok) == !stops },"\(result)")
    }
    let sent = ["clickType":2,"shortcut":2][route] ?? 1
    #expect(page.receipts.count == posted + (stops ? 0 : sent),"\(page.receipts)")
}
#endif
