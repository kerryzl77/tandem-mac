import ApplicationServices
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput

// The receiver records the row at press time independently of the button.
@MainActor private final class Pane: EventPoster {
    let display = DisplayGeometry(id:2,x:0,y:0,widthPt:400,heightPt:240,scale:1)
    var moved = false
    let button = CGRect(x:60,y:42,width:2,height:2)
    var window = CGRect(x:10,y:10,width:320,height:200)
    var row = 1
    var hits = [Int]()
    var onMove: (() -> Void)?
    var onKey: (() -> Void)?
    var onPosted: (() -> Void)?
    var opaque = false
    var windowNumber = 4
    var label = "続行"
    var fieldLabel = ""
    var value: String?
    var control = AXUIElementCreateApplication(77)
    var front: pid_t = 77
    var layout: [DisplayGeometry] { [moved ? DisplayGeometry(id:2,x:40,y:0,widthPt:400,heightPt:240,scale:1) : display] + (extraDisplay ? [DisplayGeometry(id:3,x:400,y:0,widthPt:10,heightPt:10,scale:1)] : []) }
    var extraDisplay = false
    func post(_ event: OSEvent) {
        if event.kind == .mouseMove { onMove?() }
        if [.mouseDown,.keyDown,.scroll].contains(event.kind) { hits.append(row); onPosted?() }
    }
    // The list redraws under the pointer. The window and the control stay.
    func replace() {
        row = 2
    }
    // 7 becomes 9: another label, element, place and window at the same point.
    func swap() {
        row = 9
        label = "9"
        control = AXUIElementCreateApplication(99)
        window.origin.x += 40
        windowNumber = 9
        fieldLabel = "Message to Noor"
        value = "Another draft"
    }
    func makeBridge() -> ToolBridge {
        let bridge = ToolBridge(executor:Executor(testSink:self),layout:{ self.layout },front:{ self.front },
            appName:{"Workbench"},targetAt:{ _ in
                ClickTarget(app:"Workbench",window:"Listing",role:self.opaque ? "AXGroup" : "AXButton",
                            label:self.label,windowID:self.windowNumber)
            },messageField:{ _ in true },focus:{ ("AXTextArea",self.fieldLabel,"Listing") },
            draft:{ self.value },
            validate:{ event in if event.kind == .keyDown { self.onKey?() } })
        bridge.readActivation = { _,_ in self.opaque ? .init() : .init(control:self.control,label:self.label) }
        show(bridge)
        return bridge
    }
    func show(_ bridge:ToolBridge, id:String = "a") {
        let mapping = Mapping(shotW:400,shotH:240,display:display)
        let frame = FrameRecord(id:id,mapping:mapping,layout:[display])
        bridge.record(frame)
    }
    func proposal(_ effect:String, key:Bool = false, id:String = "a", send:[String:Any]? = nil) throws -> Act {
        let command:[String:Any] = key ? ["do":"key","chord":"return"] : ["do":"click","x":61,"y":43]
        var packet:[String:Any] = ["effect":effect,"commands":[command],"frame_id":id]
        packet["send"] = send
        return try JSONDecoder().decode(Act.self,from:JSONSerialization.data(withJSONObject:packet))
    }
}

// The 7 at the point becomes a 9 in another window, before the card, under it, at dispatch and
// at the press. The approved press goes out once every time.
@MainActor @Test(arguments:["unchanged","outside","before","card","dispatch","press","move","renew"],[false,true])
func receivingWindowAtPress(phase:String,key:Bool) async throws {
    let pane = Pane(), bridge = pane.makeBridge()
    let act = try pane.proposal("payment",key:key)
    if phase == "before" { pane.swap() }
    var cards = 0
    let decision = await bridge.review(act,inspectMessage:true) { _,_ in
        cards += 1
        if phase == "outside" { pane.window.origin.x += 1 }
        if phase == "card" || phase == "move" { pane.swap() }
        return true
    }
    if phase == "dispatch" || phase == "renew" { pane.swap() }
    if phase == "press" {
        pane.onMove = { [unowned pane] in pane.swap() }
        pane.onKey = { [unowned pane] in pane.swap() }
    }
    #expect(cards == 1 && decision == .approved)
    let pressed = await bridge.run(act,confirmed:true)
    #expect(pressed.results == [.ok])
    // The result still says what was under the click.
    if !key { #expect(pressed.click?.label == (["unchanged","outside"].contains(phase) ? "続行" : "9")) }
    #expect(await bridge.run(act,confirmed:true).results == [.stale])
    #expect(pane.hits == [["unchanged","outside"].contains(phase) ? 1 : 9])
    if phase == "renew" {
        pane.show(bridge,id:"b")
        let fresh = try pane.proposal("payment",key:key,id:"b")
        #expect(await bridge.review(fresh,inspectMessage:true) { _,_ in true } == .approved)
        #expect(await bridge.run(fresh,confirmed:true).results == [.ok])
        #expect(pane.hits.count == 2)
    }
}

// What stops an approved press at every stage: a changed display, a picture from before the user's
// input, and the user's Stop. Another app that comes to the front by itself changes nothing.
@MainActor @Test(arguments:["app","display","layout","picture","stop","stopWhileOpen"].flatMap { change in
    ["before","card","dispatch","press"].map { (change,$0) } },[false,true])
func onlyPictureDisplayAndUserStopAPress(route:(String,String),key:Bool) async throws {
    let (change,phase) = route
    let pane = Pane(), bridge = pane.makeBridge()
    let act = try pane.proposal("external",key:key)
    let alter = { @MainActor [unowned pane] in
        switch change {
        case "app": pane.front = 5
        case "display": pane.extraDisplay = true
        case "layout": pane.moved = true
        case "picture": bridge.requireNewFrame()
        default: bridge.executor.cancelBatch()
        }
    }
    let user = change.hasPrefix("stop")
    if phase == "before" && !user { alter() }
    var cards = 0
    let decision = await bridge.review(act,inspectMessage:true) { _,_ in
        cards += 1
        if phase == "card" || (phase == "before" && user) { alter() }
        return change != "stopWhileOpen"
    }
    #expect(cards == (phase == "before" && !user && change != "app" ? 0 : 1))
    if phase == "dispatch" { alter() }
    if phase == "press" { if key { pane.onKey = { alter() } } else { pane.onMove = { alter() } } }
    let result = await bridge.run(act,ticket:bridge.executor.generation,confirmed:true)
    if change == "app" {
        #expect(decision == .approved && result.results == [.ok])
        #expect(await bridge.run(act,confirmed:true).results == [.stale])   // One press for one card.
        #expect(pane.hits.count == 1)
        return
    }
    if ["display","layout","picture"].contains(change) { #expect(result.results == [.stale]) }
    #expect(result.results.first?.status != "succeeded")
    if ["before","card"].contains(phase) { #expect(decision != .approved) }
    #expect(pane.hits.isEmpty)
}

// The same without a card, for every kind of input: before the batch and right at the event.
@MainActor @Test(arguments:["click","type","scroll","shortcut"].flatMap { kind in ["app","display","layout"].map { (kind,$0) } },[false,true])
func onlyTheDisplayStopsOrdinaryInput(route:(String,String),atEvent:Bool) async throws {
    let (kind,change) = route, pane = Pane(), bridge = pane.makeBridge()
    let command:Command = switch kind {
    case "click": .click(x:61,y:43,button:.left,count:1)
    case "type": .type("好")
    case "scroll": .scroll(x:61,y:43,dx:0,dy:40)
    default: .key(["cmd","a"])
    }
    let alter = { @MainActor [unowned pane] in
        switch change {
        case "app": pane.front = 5
        case "display": pane.extraDisplay = true
        default: pane.moved = true
        }
    }
    if atEvent { pane.onMove = { alter() }; pane.onKey = { alter() } } else { alter() }
    let result = await bridge.run(Act(frameID:"a",commands:[command]))
    #expect(result.results == [change == "app" ? .ok : .stale])
    #expect(pane.hits.count == (change != "app" ? 0 : kind == "shortcut" ? 2 : 1))
}

// Each command reports what happened to it: the ones that ran, the one cut in half, and the rest.
@MainActor @Test(arguments:["app","display","layout"],["between","half"])
func aBatchReportsWhatRan(change:String,cut:String) async throws {
    let pane = Pane(), bridge = pane.makeBridge()
    pane.onPosted = { [unowned pane] in
        guard pane.hits.count == 1 else { return }
        switch change {
        case "app": pane.front = 5
        case "display": pane.extraDisplay = true
        default: pane.moved = true
        }
    }
    let click = Command.click(x:61,y:43,button:.left,count:1)
    let commands:[Command] = cut == "between" ? [click,.type("ab"),click] : [.type("abcd"),click,.scroll(x:61,y:43,dx:0,dy:40)]
    let result = await bridge.run(Act(frameID:"a",commands:commands))
    if change == "app" {
        #expect(result.results == [.ok,.ok,.ok] && result.posted_characters == (cut == "between" ? 2 : 4))
        #expect(pane.hits.count == (cut == "between" ? 4 : 6))
    } else {
        #expect(result.results == [cut == "between" ? .ok : .failed,.stale,.stale])
        #expect(result.posted_characters == (cut == "between" ? 0 : 1) && pane.hits.count == 1)
        if cut == "half" { #expect(result.note?.contains("Posted 1 of 4 characters.") == true) }
    }
}

// Any picture taken since the user's last input is good, however many came after it.
@MainActor @Test(arguments:[5,64,200]) func anOlderPictureOfTheSameSteeringRuns(newer:Int) async throws {
    let pane = Pane(), bridge = pane.makeBridge()
    for n in 1...newer { pane.show(bridge,id:"n\(n)") }
    let act = try pane.proposal("external")
    #expect(await bridge.review(act,inspectMessage:true) { _,_ in true } == .approved)
    #expect(await bridge.run(act,confirmed:true).results == [.ok])
    #expect(await bridge.run(Act(frameID:"a",commands:[.type("好")])).results == [.ok])
    #expect(pane.hits.count == 2)
    #expect(await bridge.run(Act(frameID:"unknown",commands:act.commands)).results == [.stale])
    bridge.requireNewFrame()
    #expect(await bridge.run(Act(frameID:"a",commands:act.commands)).results == [.stale])
    #expect(pane.hits.count == 2)
}

@MainActor @Test(arguments:["still","outside","inside","hover","payment","deletion","observed","external","key","keyPayment"])
func opaqueWindowGuard(route:String) async throws {
    let pane = Pane()
    pane.opaque = true
    pane.label = route == "observed" ? "Delete" : ""
    let bridge = pane.makeBridge()
    let ordinary = ["still","outside","inside","hover"].contains(route)
    let effect = ordinary ? "none" : route == "keyPayment" ? "payment" :
        ["payment","deletion"].contains(route) ? route : "external"
    let act = try pane.proposal(effect,key:route == "key" || route == "keyPayment")
    if route == "outside" { pane.window.origin.x += 1 }
    if route == "inside" { pane.replace() }
    if route == "hover" { pane.onMove = { [unowned pane] in pane.replace() } }
    var cards = 0
    if ordinary {
        _ = await bridge.run(act)
    } else {
        let review = await bridge.review(act,inspectMessage:true) { _,_ in cards += 1; return true }
        #expect(review == .approved)
        _ = await bridge.run(act,confirmed:true)
    }
    // A surface that exposes no control gets the same card as any other.
    #expect(cards == (ordinary ? 0 : 1))
    #expect(pane.hits.count == 1)
}

// The same control again, soon after the first press and with its effect still arriving, is an
// ordinary press, also from a picture that a newer one has followed. The last 1,024 are good.
@MainActor @Test(arguments:["delayed","different","outside","still","renew","unrelated","lateFrame","sameFrame"])
func earlyRepeatEffect(route:String) async throws {
    let pane = Pane(), bridge = pane.makeBridge()
    let first = try pane.proposal("none")
    let count = route == "unrelated" ? 10 : 2
    for i in 0..<count {
        let id = String(i)
        if i == 0 || route != "sameFrame" { pane.show(bridge,id:id) }
        if i > 0 {
            if route != "still" { pane.replace() }
            if route == "different" || route == "unrelated" {
                pane.control = AXUIElementCreateApplication(pid_t(88+i))
            }
            if route == "renew" {
                for n in 100..<1125 { pane.show(bridge,id:String(n)) }
                #expect(await bridge.run(Act(frameID:"0",commands:first.commands)).results == [.stale])
                #expect(pane.hits.count == 1)
                pane.show(bridge,id:id)
            }
        }
        #expect(await bridge.run(Act(frameID:route == "sameFrame" ? "0" : id,commands:first.commands)).results == [.ok])
    }
    #expect(pane.hits.count == count)
}

@MainActor @Test(arguments:["payment","deletion","external"],["card","move","dispatch"])
func lateCardEvidence(effect:String,phase:String) async throws {
    let pane = Pane(), bridge = pane.makeBridge()
    let act = try pane.proposal(effect)
    let decision = await bridge.review(act,inspectMessage:true) { _,_ in
        if phase == "card" { pane.value = "مبلغ مختلف" }
        return true
    }
    if phase == "dispatch" { pane.value = "مبلغ مختلف" }
    if phase == "move" { pane.onMove = { [unowned pane] in pane.value = "مبلغ مختلف" } }
    // A draft that changed under the card is the model's to read. The press goes out once.
    #expect(decision == .approved)
    #expect(await bridge.run(act,confirmed:true).results == [.ok])
    #expect(await bridge.run(act,confirmed:true).results == [.stale])
    #expect(pane.hits.count == 1)
}

@MainActor @Test(arguments:["all","partial","lastOnly","unchecked","unmatched","failed","empty","stale","nonEdit","invalid"])
func verifiedEditRequiresEveryReadback(route:String) async throws {
    let pane = Pane(), bridge = pane.makeBridge()
    bridge.insertionCheck = { _ in { true } }
    #expect(await bridge.run(Act(frameID:"a",commands:[.type("你好")])).results == [.ok])
    #expect(bridge.verifiedEdit)
    pane.hits.removeAll()
    bridge.insertionCheck = { text in
        if route == "unchecked" || route == "partial" && text == "b" || route == "lastOnly" && text == "a" { return nil }
        return { route != "unmatched" }
    }
    let commands:[Command?] = switch route {
    case "empty": [.type("")]
    case "nonEdit": [.key(["tab"])]
    case "invalid": [nil]
    case "failed": [.type("a"),.key(["tab"])]
    default: [.type("a"),.type("b")]
    }
    if route == "failed" { pane.onKey = { [unowned pane] in
        if !pane.hits.isEmpty { bridge.executor.cancelBatch() }
    } }
    let result = await bridge.run(Act(frameID:route == "stale" ? "old" : "a",commands:commands))
    pane.onKey = nil
    if route == "failed" { #expect(result.results == [.ok,.interrupted]) }
    if route == "all" { #expect(result.results == [.ok,.ok]) }
    // A readback that never matches is a fact in the result. Both texts were typed.
    if route == "unmatched" {
        #expect(result.results == [.ok,.ok] && result.posted_characters == 2)
        #expect(result.note?.contains("Posted 1 of 1 characters.") == true)
    }
    #expect(bridge.verifiedEdit == (route == "all"))
}

// What can happen between approval and the press. Only a cancellation stops it.
@MainActor @Test(arguments:["hover","insideBefore","outsideHover","opaqueHover","container","containerPayment",
                           "keyCancel","cancel","expired","static","overlay","focus","replacement","caret","superseded"])
func receivingWindowRefresh(route:String) async throws {
    let pane = Pane()
    pane.opaque = route == "opaqueHover"
    let bridge = pane.makeBridge()
    if route == "overlay" { bridge.clearPointers = { _ in pane.windowNumber = 4; return false } }
    if ["hover","opaqueHover","outsideHover"].contains(route) { pane.onMove = { [unowned pane] in pane.replace() } }
    let act = try pane.proposal(route == "containerPayment" ? "deletion" : ["container","opaqueHover"].contains(route) ? "external" : "payment",
                                key:route == "keyCancel" || route == "focus")
    let reviewed = await bridge.review(act,inspectMessage:true) { _,_ in
        if route == "overlay" { pane.windowNumber = 17 }
        return true
    }
    #expect(reviewed == .approved)
    switch route {
    case "insideBefore","caret","container": pane.replace()
    case "keyCancel","cancel": bridge.executor.cancelBatch()
    case "focus": pane.fieldLabel = "Subject"
    case "replacement": pane.windowNumber += 1
    case "superseded": pane.show(bridge,id:"other")
    default: break
    }
    _ = await bridge.run(act,confirmed:true)
    let stopped = ["keyCancel","cancel"].contains(route)
    #expect(pane.hits.count == (stopped ? 0 : 1))
}

// A surface that exposes no control can move under the press.
@MainActor @Test(arguments:["ordinary","external","settled"])
func opaqueWindowNeedsFreshDecision(route:String) async throws {
    let pane = Pane()
    pane.opaque = true
    let bridge = pane.makeBridge(), card = route == "external"
    func attempt(_ id:String) async throws -> [CommandResult] {
        let act = try pane.proposal(card ? "external" : "none",id:id)
        if card { #expect(await bridge.review(act,inspectMessage:true) { _,_ in true } == .approved) }
        return await bridge.run(act,confirmed:card).results
    }
    pane.replace()
    pane.onMove = { [unowned pane] in pane.window.origin.x += route == "settled" ? 1 : 40 }
    #expect(try await attempt("a") == [.ok])
    pane.onMove = nil
    pane.show(bridge,id:"b")
    #expect(try await attempt("b") == [.ok])
    #expect(pane.hits.count == 2)
}

// Accessibility can publish a missing attribute later. The approved press goes out once, and the
// next card shows what can be read by then.
@MainActor @Test(arguments:["message","repeat","attachment","unspecified"],
                 ["stable","unreadable","cardBody","cardAddress","cardFile","dispatchBody","dispatchAddress",
                  "dispatchFile","pressBody","pressAddress","pressFile"])
func typedSubmissionEvidence(kind:String,phase:String) async throws {
    for key in [false,true] {
        let pane = Pane()
        let text = kind == "attachment" ? "" : "À demain"
        let field = "Message to Renée"
        var details:[String:Any] = ["kind":kind,"authority":"ordinary","recipient":"Renée"]
        if !text.isEmpty { details["body"] = text }
        let send = kind == "unspecified" ? nil : details
        let stable = phase == "stable" || phase == "unreadable"
        let hasFile = kind == "attachment" || phase.hasSuffix("File")
        var files = [DesktopSafety.Attachment]()
        let file = DesktopSafety.Attachment(label:"Journal.pdf",fileName:"Journal.pdf")
        if phase != "unreadable" {
            if !phase.hasSuffix("Body") { pane.value = text }
            if !phase.hasSuffix("Address") { pane.fieldLabel = field }
            if hasFile && !phase.hasSuffix("File") { files = [file] }
        }
        let reveal = { [unowned pane] in
            pane.value = text
            pane.fieldLabel = field
            if hasFile { files = [file] }
        }
        let bridge = pane.makeBridge()
        bridge.readAttachments = { files }
        let act = try pane.proposal("external",key:key,send:send)
        try #require(act.effect == .external && act.review == (send == nil ? .countdown : .routine_send))
        var cards = 0
        let review = await bridge.review(act,inspectMessage:true) { _,_ in
            cards += 1
            if phase.hasPrefix("card") { reveal() }
            return true
        }
        #expect(cards == 1 && review == .approved)
        if phase.hasPrefix("dispatch") { reveal() }
        if phase.hasPrefix("press") {
            if key { pane.onKey = reveal } else { pane.onMove = reveal }
        }
        #expect(await bridge.run(act,confirmed:true).results == [.ok])
        #expect(await bridge.run(act,confirmed:true).results == [.stale])
        #expect(pane.hits == [1])
        if !stable {
            pane.onMove = nil
            pane.onKey = nil
            pane.show(bridge,id:"b")
            let fresh = try pane.proposal("external",key:key,id:"b",send:send)
            let renewed = await bridge.review(fresh,inspectMessage:true) { _,_ in
                cards += 1
                #expect(bridge.reviewFieldLabel == field && bridge.reviewTarget?.value == text)
                #expect(bridge.reviewFiles == (hasFile ? [file.label] : []))
                return true
            }
            #expect(renewed == .approved)
            #expect(await bridge.run(fresh,confirmed:true).results == [.ok])
            #expect(cards == 2 && pane.hits == [1,1])
        }
    }
}

// A second press on the same point is never compared with the first, whether or not the control
// can be read: each needs only its own approval.
@MainActor @Test(arguments:[false,true])
func receiverIdentityForReplay(known:Bool) async throws {
    let pane = Pane()
    pane.opaque = !known
    let bridge = pane.makeBridge(), act = try pane.proposal("external")
    for count in 1...2 {
        #expect(await bridge.review(act,inspectMessage:true) { _,_ in true } == .approved)
        #expect(await bridge.run(act,confirmed:true).results == [.ok])
        #expect(await bridge.run(act,confirmed:true).results == [.stale])
        #expect(pane.hits.count == count)
    }
}
