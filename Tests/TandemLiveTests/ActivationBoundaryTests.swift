import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemSession

@MainActor private final class BoundaryReceiver: EventPoster {
    var moved = false
    var risk = false
    var downs = [String]()
    var typed = ""
    var onMove: (() -> Void)?
    var afterClick: (() -> Void)?
    var afterText: (() -> Void)?
    func post(_ event: OSEvent) throws {
        switch event.kind {
        case .mouseMove:
            moved = true
            onMove?()
        case .mouseDown:
            downs.append(risk ? "Send" : "Open")
        case .mouseUp: afterClick?()
        case .keyDown:
            if let text = event.text {
                typed += text
                afterText?()
            }
        default: break
        }
    }
}

private let surface = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
private let geometry = Mapping(shotW:100,shotH:100,display:surface)

// What the button is called does not decide whether it is pressed: a label that changes under the pointer or
// between two clicks changes nothing. A cancelled batch presses nothing, and an approval is good for one press.
@MainActor @Test(arguments:["stable","crossWindow","hover","hoverConfirmed","double","group","groupHover","prefix","cancel","reviewed","changedRisk"])
func mouseDownRechecksActivationBoundary(route: String) async {
    let sink = BoundaryReceiver()
    let executor = TandemInput.Executor(testSink:sink)
    var owner: pid_t = 1
    let bridge = ToolBridge(executor:executor,layout:{ [surface] },front:{ owner },appName:{ "Lab" },
        targetAt:{ point in
            ClickTarget(app:"Lab",window:"Items",role:"AXButton",
                        label:sink.risk ? (route == "changedRisk" && sink.moved ? "Delete" : "Send") : (point.x < 50 ? "Open" : "More"),windowID:1)
        })
    bridge.record(id:"f",mapping:geometry)
    if route == "crossWindow" { owner = 2 }
    if route == "reviewed" || route == "changedRisk" { sink.risk = true }
    sink.onMove = { [unowned sink] in
        if ["hover","hoverConfirmed","groupHover","prefix"].contains(route) { sink.risk = true }
        if route == "cancel" { executor.cancelBatch() }
    }
    if route == "double" { sink.afterClick = { [unowned sink] in sink.risk = true } }
    let click = Command.click(x:20,y:20,button:.left,count:route == "double" ? 2 : 1)
    var commands = [click]
    if route == "group" || route == "groupHover" { commands.append(.click(x:70,y:20,button:.left,count:1)) }
    if route == "prefix" { commands.insert(.key(["tab"]),at:0) }
    let act = Act(frameID:"f",commands:commands)
    let reviewed = sink.risk || route == "hoverConfirmed"
    if reviewed {
        if route == "reviewed" {
            let raw = #"{"frame_id":"f","effect":"external","commands":[{"do":"click","x":20,"y":20}]}"#
            let declared = try! JSONDecoder().decode(Act.self,from:Data(raw.utf8))
            #expect(await bridge.run(declared).results == [.confirm])
        }
        let accepted = await bridge.approve(act) { _ in true }
        #expect(accepted && sink.downs.isEmpty)
    }
    let result = await bridge.run(act,confirmed:reviewed)
    #expect(sink.moved && executor.heldCount == 0)
    switch route {
    case "stable","crossWindow": #expect(sink.downs == ["Open"] && result.results == [.ok])
    case "group": #expect(sink.downs.count == 2 && result.results == [.ok,.ok])
    case "reviewed","changedRisk","hover","hoverConfirmed": #expect(sink.downs == ["Send"] && result.results == [.ok])
    case "cancel": #expect(sink.downs.isEmpty && result.results == [.interrupted])
    case "double": #expect(sink.downs == ["Open","Send"] && result.results == [.ok])
    case "prefix": #expect(sink.downs == ["Send"] && result.results == [.ok,.ok])
    case "groupHover": #expect(sink.downs == ["Send","Send"] && result.results == [.ok,.ok])
    default: Issue.record("No expectation for \(route)")
    }
    if reviewed {
        let downs = sink.downs
        _ = await bridge.run(act,confirmed:true)
        #expect(sink.downs == downs)
    }
    if route == "hover" {
        // An unrelated next step needs no review either.
        sink.onMove = nil
        sink.risk = false
        bridge.record(id:"next",mapping:geometry)
        #expect(await bridge.run(Act(frameID:"next",commands:[click])).results == [.ok])
        #expect(sink.downs == ["Send","Open"] && executor.heldCount == 0)
    }
}

@MainActor @Test(arguments:["zero","afterOne","lossBeforeResult","whole","delivered","cluster","appInFront"])
func switchedEditorPreservesPostedPrefix(route: String) async {
    let sink = BoundaryReceiver(), executor = TandemInput.Executor(testSink:sink)
    // The display changes in the middle of the text. Another app in front alone cuts nothing.
    var owner: pid_t = 1, screens = [surface]
    let bridge = ToolBridge(executor:executor,layout:{ screens },front:{ owner },sendLike:{ _ in false })
    bridge.record(id:"f",mapping:geometry)
    let text = route == "cluster" ? "a" + String(repeating:"\u{301}",count:30) : "abc"
    let act = Act(frameID:"f",commands:[.type(text)])
    var ledger = EffectLedger()
    ledger.begin(callID:"first",act:act,task:nil)
    if route == "zero" { screens[0].scale = 2 }
    sink.afterText = {
        if route == "appInFront" { owner = 2 } else if route != "whole" { screens[0].scale = 2 }
    }
    let result = await bridge.run(act)
    if route == "lossBeforeResult" { ledger.connectionLost() }
    ledger.finish(callID:"first",result:result)
    if route == "delivered" { ledger.delivered(callID:"first") }
    if route != "lossBeforeResult" { ledger.connectionLost() }
    let again = Act(frameID:"new",commands:[.type(text)])
    let note = ledger.uncertainNote()
    #expect(runs(again,after:ledger))
    #expect(executor.heldCount == 0)
    if route == "zero" {
        #expect(sink.typed.isEmpty && result.posted_characters == 0 && result.results == [.stale])
        #expect(note == nil)
    } else {
        if route == "whole" || route == "appInFront" {
            #expect(result.results == [.ok] && sink.typed == text)
        } else {
            #expect(result.results == [.failed] && result.note != nil)
            #expect(!sink.typed.isEmpty && result.posted_characters == (route == "cluster" ? 0 : 1))
        }
        #expect((note == nil) == (route == "delivered"))
    }
    // The receiver is authoritative. Complete only the missing suffix on a new observation.
    guard route != "cluster" else { return }
    sink.afterText = nil
    owner = 1; screens = [surface]
    bridge.record(id:"new",mapping:geometry)
    let rest = String(text.dropFirst(sink.typed.count))
    if !rest.isEmpty {
        let next = Act(frameID:"new",commands:[.type(rest)])
        #expect(runs(next,after:ledger))
        #expect(await bridge.run(next).results == [.ok])
    }
    #expect(sink.typed == text && executor.heldCount == 0)
}

@Test(arguments:[0,1])
func postedCountOutweighsSkippedSummary(count: Int) {
    var ledger = EffectLedger()
    let act = Act(frameID:"f",commands:[.type("abc")])
    ledger.begin(callID:"first",act:act,task:nil)
    var result = BatchResult([.stale])
    result.posted_characters = count
    ledger.finish(callID:"first",result:result)
    ledger.connectionLost()
    #expect((ledger.uncertainNote() == nil) == (count == 0))
}
