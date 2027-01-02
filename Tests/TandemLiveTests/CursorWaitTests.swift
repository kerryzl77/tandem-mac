import ApplicationServices
import CoreVideo
import Foundation
import Testing
@testable import TandemCapture
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive

#if DEBUG
// A composer with a cursor, a recipient line and one button. Pictures come
// from the real capture. The receiver counts presses and records what it held.
@MainActor private final class Composer: EventPoster {
    struct Receipt: Equatable { var kind:String; var recipient:UInt8; var text:String }
    let capture = Capture()
    var display = DisplayGeometry(id:1,x:0,y:0,widthPt:1024,heightPt:640,scale:2)
    let pane = CGRect(x:100,y:100,width:600,height:400)
    let button = CGRect(x:600,y:440,width:80,height:30)
    let editorBox = CGRect(x:120,y:300,width:400,height:120)
    let field = AXUIElementCreateApplication(501), send = AXUIElementCreateApplication(502)
    var control: AXUIElement
    var pressable = true, opaque = false
    var composing = true   // A button beside a draft needs a review.
    var windowNumber = 4, front:pid_t = 77
    var keyWindow = AXUIElementCreateApplication(503)
    var activeWindow: AXUIElement? = AXUIElementCreateApplication(601)

    // What is drawn. `drift` is a color offset that only the stream has.
    var cursor:UInt8 = 255, recipient:UInt8 = 40, text = "Bonjour"
    var stillFails = false
    var drift:UInt8 = 0
    var receipts = [Receipt](), refused = [String](), stills = 0
    var beforeKey: (() -> Void)?   // After every earlier check, before the key itself.
    var onMove: (() -> Void)?, onRead: (() -> Void)?, onUp: ((OSEvent) -> Void)?
    lazy var executor = Executor(testSink:self)
    lazy var bridge = makeBridge()

    init() {
        control = send
        capture.snapshot = { [unowned self] in
            stills += 1
            return (render(), stillFails ? nil : mach_absolute_time())
        }
    }

    func render(_ offset:UInt8 = 0) -> CVPixelBuffer {
        var output: CVPixelBuffer?
        CVPixelBufferCreate(nil,capture.width,capture.height,kCVPixelFormatType_32BGRA,nil,&output)
        let buffer = output!
        CVPixelBufferLockBaseAddress(buffer,[])
        defer { CVPixelBufferUnlockBaseAddress(buffer,[]) }
        let base = CVPixelBufferGetBaseAddress(buffer)!, stride = CVPixelBufferGetBytesPerRow(buffer)
        memset(base,0,stride * capture.height)
        func fill(_ x:Int, _ y:Int, _ width:Int, _ height:Int, _ value:UInt8) {
            for row in y..<y+height { memset(base + row*stride + x*4,Int32(value),width*4) }
        }
        fill(600,440,80,30,120 + offset)
        fill(120,130,200,16,recipient)
        fill(200,320,2,18,cursor)
        return buffer
    }
    // The stream delivers a frame whenever something is repainted.
    func repaint() { capture.receive(render(drift),time:mach_absolute_time()) }

    // The cursor leaves, as in an ordinary blink.
    func blink() {
        cursor = 0
        repaint()
    }

    func post(_ event:OSEvent) {
        if event.kind == .mouseMove { onMove?() }
        if event.kind == .mouseDown || event.kind == .keyDown {
            receipts.append(.init(kind:event.kind == .keyDown ? event.key ?? "text" : "click",recipient:recipient,text:text))
        }
        if event.kind == .keyUp || event.kind == .mouseUp { onUp?(event) }
    }

    private func makeBridge() -> ToolBridge {
        let bridge = ToolBridge(executor:executor,layout:{ [self.display] },front:{ self.front },appName:{
            // Read between the last still and the key itself.
            if let hook = self.onRead { self.onRead = nil; hook() }
            return "Workbench"
        },targetAt:{ _ in
            ClickTarget(app:"Workbench",window:"Listing",role:self.opaque ? "AXGroup" : self.pressable ? "AXButton" : "AXTextArea",
                        label:self.opaque ? "" : "続行",windowID:4)
        },messageField:{ _ in self.composing },focus:{ ("AXTextArea","","Listing") },
          draft:{ self.text },sendLike:{ _ in false },validate:{ event in
            if event.kind == .keyDown, let hook = self.beforeKey { self.beforeKey = nil; hook() }
        })
        bridge.readActivation = { _,_ in self.opaque ? .init() : .init(control:self.send,label:"続行") }
        CursorHooks.install(bridge,refused:{ [unowned self] in refused.append($0) })
        return bridge
    }

    func show(_ id:String) {
        repaint()
        CursorHooks.show(FrameRecord(id:id,mapping:Mapping(shotW:1024,shotH:640,display:display),layout:[display]),bridge)
    }
    func proposal(_ id:String, key:Bool = false, effect:String = "external", count:Int = 1) throws -> Act {
        let command:[String:Any] = key ? ["do":"key","chord":"return"]
            : ["do":"click","x":pressable ? 640 : 300,"y":pressable ? 455 : 400,"count":count]
        return try JSONDecoder().decode(Act.self,from:JSONSerialization.data(withJSONObject:
            ["effect":effect,"commands":[command],"frame_id":id]))
    }

    // The next ordinary request on a new picture still works.
    func nextRequestWorks() async throws {
        onMove = nil; onRead = nil; onUp = nil
        cursor = 255; stillFails = false; opaque = false; pressable = true; control = send; composing = false
        let before = receipts.count
        show("next")
        let click = Act(frameID:"next",commands:[.click(x:640,y:455,button:.left,count:1)])
        let result = await bridge.run(click)
        #expect(result.results == [.ok], "\(result) \(refused)")
        #expect(receipts.count == before + 1)
    }
}

private enum Moment: String, CaseIterable, CustomTestStringConvertible {
    case beforeCard, afterCard, dispatch, press
    var testDescription: String { rawValue }
}

// Run one reviewed press. The scene changes at the chosen moment.
@MainActor private func reviewed(_ page:Composer, _ act:Act, at moment:Moment, key:Bool,
                                 _ change:@escaping () -> Void) async -> (cards:Int,result:BatchResult?) {
    var cards = 0
    if moment == .beforeCard { change() }
    let decision = await page.bridge.review(act,inspectMessage:true) { _,_ in
        cards += 1
        if moment == .afterCard { change() }
        return true
    }
    guard decision == .approved else { return (cards,nil) }
    if moment == .dispatch { change() }
    if moment == .press { page.onMove = change; if key { page.beforeKey = change } }
    return (cards,await page.bridge.run(act,confirmed:true))
}

@MainActor @Test(arguments:Moment.allCases,[false,true])
private func blinkingCursorPressesOnce(moment:Moment, key:Bool) async throws {
    let page = Composer()
    page.show("a")
    let act = try page.proposal("a",key:key)
    let (cards,result) = await reviewed(page,act,at:moment,key:key) { page.blink() }
    #expect(cards == 1)
    #expect(result?.results == [.ok])
    #expect(page.receipts == [.init(kind:key ? "return" : "click",recipient:40,text:"Bonjour")])
    #expect(page.refused.isEmpty)
    #expect(await page.bridge.run(act,confirmed:true).results == [.stale])
    #expect(page.receipts.count == 1)
    try await page.nextRequestWorks()
}

// The stream draws the button one level brighter than a still. Nothing moved.
@MainActor @Test(arguments:["key","click","ordinary"])
func captureColorDriftPressesOnce(route:String) async throws {
    let page = Composer()
    page.drift = 1
    page.show("a")
    let act = try page.proposal("a",key:route == "key",effect:route == "ordinary" ? "none" : "external")
    if route == "ordinary" {
        page.composing = false
        page.repaint()
        #expect(await page.bridge.run(act).results == [.ok])
    } else {
        let (cards,result) = await reviewed(page,act,at:.afterCard,key:route == "key") { page.repaint() }
        #expect(cards == 1 && result?.results == [.ok])
    }
    #expect(page.receipts.count == 1 && page.refused.isEmpty)
    try await page.nextRequestWorks()
}

// A picture never stops an approved payment either. The Yes still counts for one press.
@MainActor @Test(arguments:Moment.allCases,[false,true])
private func oneLevelChangeStopsNothing(moment:Moment, key:Bool) async throws {
    let page = Composer()
    page.drift = 1
    page.show("a")
    let act = try page.proposal("a",key:key,effect:"payment")
    let (cards,result) = await reviewed(page,act,at:moment,key:key) { page.recipient += 1; page.repaint() }
    #expect(cards == 1 && result?.results == [.ok])
    #expect(await page.bridge.run(act,confirmed:true).results == [.stale])
    #expect(page.receipts.count == 1 && page.refused.isEmpty)
    try await page.nextRequestWorks()
}

// While the card shows, only a cancellation or a changed display stops the press.
@MainActor @Test(arguments:["blink","permanent","sampleFails","cancel","display","app","window","control"],[false,true])
func onlyTheUserOrTheDisplayStopsACard(route:String, key:Bool) async throws {
    let page = Composer()
    page.show("a")
    let act = try page.proposal("a",key:key,effect:"payment")
    let (cards,result) = await reviewed(page,act,at:.afterCard,key:key) {
        page.blink()
        switch route {
        case "blink": page.cursor = 255; page.repaint()
        case "sampleFails": page.stillFails = true
        case "cancel": page.executor.cancelBatch()
        case "display": page.display.scale = 1
        case "app": page.front = 78
        case "window": page.windowNumber = 9; page.keyWindow = page.send
        case "control": page.control = AXUIElementCreateApplication(777)
        default: break
        }
    }
    let same = !["cancel","display"].contains(route)
    #expect(cards == 1 && (result?.results == [.ok]) == same)
    #expect(page.receipts.count == (same ? 1 : 0))
    // Everything going back to how it was does not restore the approval.
    page.display.scale = 2; page.windowNumber = 4; page.front = 77; page.control = page.send
    #expect(await page.bridge.run(act,confirmed:true).results == [.stale])
    #expect(page.receipts.count == (same ? 1 : 0))
    try await page.nextRequestWorks()
}

// Clicking into a text field needs no card. A repaint elsewhere says nothing about the field.
@MainActor @Test(arguments:[false,true])
func ordinaryFieldClickSurvivesBlink(recipient:Bool) async throws {
    let page = Composer()
    page.pressable = false
    page.show("a")
    page.blink()
    if recipient { page.recipient += 1; page.repaint() }
    let act = Act(frameID:"a",commands:[.click(x:300,y:400,button:.left,count:1)])
    #expect(await page.bridge.run(act).results == [.ok])
    #expect(page.receipts.count == 1)
    #expect(page.refused.isEmpty)
    try await page.nextRequestWorks()
}

// The model gets the newest picture. Nothing waits for a cursor or takes a second one.
@MainActor @Test func theNewestPictureNeedsNoStill() throws {
    let page = Composer()
    page.show("a")
    page.blink()
    let shown = try page.capture.buffer()
    CVPixelBufferLockBaseAddress(shown,.readOnly)
    defer { CVPixelBufferUnlockBaseAddress(shown,.readOnly) }
    let base = try #require(CVPixelBufferGetBaseAddress(shown))
    #expect(base.load(fromByteOffset:325 * CVPixelBufferGetBytesPerRow(shown) + 200 * 4,as:UInt8.self) == 0)
    #expect(page.stills == 0)
}

// Unapproved keys reach whatever is in front when they are posted. Only a changed display stops them.
@MainActor @Test(arguments:["still","front","display","displayBetween","window","unknownWindow","between","betweenWindow","ownClick","ownShortcut","ownWindow","type","typeWindow"])
func ordinaryKeysReachTheAppInFront(route:String) async throws {
    let page = Composer()
    page.show("a")
    let other = AXUIElementCreateApplication(602)
    var commands:[Command?] = [.key(["cmd","a"])]
    var posted = 2, results:[CommandResult] = [.ok]
    switch route {
    case "front": page.front = 90
    case "display": page.display.scale = 1; results = [.stale]; posted = 0
    case "displayBetween":
        commands = [.key(["cmd","a"]),.type("x"),.key(["delete"])]
        page.onUp = { event in if event.text == "x" { page.display.scale = 1 } }
        results = [.ok,.ok,.stale]; posted = 3
    case "window": page.activeWindow = other
    case "unknownWindow": page.activeWindow = nil
    case "between":
        // Another app comes forward by itself while text is being typed.
        commands = [.key(["cmd","a"]),.type("x"),.key(["delete"])]
        page.onUp = { event in if event.text == "x" { page.front = 90 } }
        results = [.ok,.ok,.ok]; posted = 4
    case "betweenWindow":
        commands = [.type("xy")]
        page.onUp = { _ in page.activeWindow = other }
    case "ownClick":
        page.pressable = false
        page.show("a")
        commands = [.click(x:300,y:400,button:.left,count:1),.key(["cmd","a"])]
        page.onUp = { event in if event.kind == .mouseUp { page.front = 90; page.activeWindow = other } }
        results = [.ok,.ok]; posted = 3
    case "ownShortcut":
        commands = [.key(["cmd","n"]),.key(["cmd","a"])]
        page.onUp = { _ in page.activeWindow = other }
        results = [.ok,.ok]; posted = 4
    case "ownWindow":
        // The new window opens after the first character has been posted.
        commands = [.key(["cmd","n"]),.type("xy")]
        page.onUp = { event in if event.text == "x" { page.activeWindow = other } }
        results = [.ok,.ok]; posted = 4
    case "type": commands = [.type("x")]; page.front = 90; posted = 1
    case "typeWindow": commands = [.type("x")]; page.activeWindow = other; posted = 1
    default: break
    }
    let result = await page.bridge.run(Act(frameID:"a",commands:commands))
    #expect(result.results == results)
    #expect(page.receipts.count == posted)
    #expect(page.refused == (route == "displayBetween" ? ["dispatch frame"] : []))
    page.front = 77; page.display.scale = 2
    try await page.nextRequestWorks()
}

@MainActor private final class Wire: Brain, SessionLog {
    var legacyActions = true
    let (events, stream) = AsyncStream<Data>.makeStream()
    func connect(key:String) async throws {}
    func send(_ event:Object) throws {}
    func close() { stream.finish() }
    func write(_ direction:String, _ event:Object) {}
    func safe(_ text:String) -> String { text }
}

// The first picture is taken at once.
@MainActor @Test func firstPictureIsTakenAtOnce() async throws {
    let wire = Wire()
    var pictures = 0
    let brain = LiveBrain(transport:wire,log:wire,capture:{
        pictures += 1
        return (Frame(id:"f_1",bounds:CGRect(x:0,y:0,width:100,height:100),width:100,height:100),Data([0]),1)
    },execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    brain.initialFrameReady = true
    for line in [#"{"type":"session.started"}"#,#"{"type":"response.output_text.done","text":"Ready"}"#,
                 #"{"type":"response.completed"}"#] { wire.stream.yield(Data(line.utf8)) }
    wire.close()
    #expect(try await brain.run {} == "Ready")
    #expect(pictures == 1)
}
#endif
