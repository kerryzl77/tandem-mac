import Foundation
import Testing
@testable import TandemCore
import TandemInput

@MainActor private final class ControlSink: EventPoster {
    var clicks = 0, returns = 0
    func post(_ event: OSEvent) throws {
        if event.kind == .keyDown, event.key == "return" { returns += 1 }
        if event.kind == .mouseDown { clicks += 1 }
    }
}

@MainActor @Test(arguments: ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"])
func editingTextDoesNotActivateASensitiveControl(role: String) async throws {
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let sink = ControlSink()
    let bridge = ToolBridge(executor: TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{ 1 },
        messageField:{ _ in true })
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let click = Act(frameID:"f",commands:[.click(x:10,y:10,button:.left,count:1)])
    let edit = await bridge.run(click)
    #expect(edit.results == [.ok])
    #expect(sink.clicks == 1)

    // Return there waits for a card only if the model declares a send.
    let submit = try JSONDecoder().decode(Act.self,from:Data(
        #"{"frame_id":"f","effect":"external","commands":[{"do":"key","chord":"return"}]}"#.utf8))
    #expect(await bridge.run(submit).results == [.confirm] && sink.returns == 0)
    #expect(await bridge.run(Act(frameID:"f",commands:[.key(["return"])])).results == [.ok] && sink.returns == 1)
    // The button beside it runs too. Its name decides nothing, and the name of a field is never its draft.
    let send = await bridge.run(Act(frameID:"f",commands:[.click(x:50,y:10,button:.left,count:1)]))
    #expect(send.results == [.ok])
    #expect(sink.clicks == 2)
    for field in [true,false] {
        let named = DesktopSafety.sendLikeControl { key in
            if key == "AXRole" { return field ? role : "AXButton" }
            guard key == "AXValue" else { return nil }
            if field { Issue.record("The draft was read as a control label") }
            return "Send the reply"
        }
        #expect(named == !field)
    }
}

@Test(arguments: ["AXButton", "AXMenuItem", "AXUnknown", "AXGroup", "AXStaticText", ""])
func sensitiveControlsKeepTheirReview(role: String) {
    for attribute in ["AXTitle", "AXDescription", "AXValue"] {
        for (name,found) in [("Pay now",true),("Send now",true),("Archive",false)] {
            let attributes = ["AXRole":role, attribute:name]
            #expect(DesktopSafety.sendLikeControl { attributes[$0] } == found)
        }
    }
}

@Test func onlyAButtonWithNoSignOfItsEffectIsPlain() {
    #expect(DesktopSafety.plainButton(role:"AXButton",subrole:"",opens:false))
    #expect(DesktopSafety.plainButton(role:"AXButton",subrole:"AXUnknown",opens:false))
    #expect(!DesktopSafety.plainButton(role:"AXButton",subrole:"",opens:true))
    for subrole in ["AXToggle","AXSwitch","AXTabButton","AXCloseButton"] {
        #expect(!DesktopSafety.plainButton(role:"AXButton",subrole:subrole,opens:false))
    }
    for role in ["AXCheckBox","AXRadioButton","AXPopUpButton","AXMenuItem","AXTextArea","AXGroup",""] {
        #expect(!DesktopSafety.plainButton(role:role,subrole:"",opens:false))
    }
}

@Test func aPageIsKnownOnlyIfEveryFrameIs() {
    func sites(_ page:String?,_ frames:String?...) -> Set<Int>? { DesktopSafety.sites(page:page,frames:frames) }
    let mail = sites("https://mail.example.com/a")
    #expect(mail?.count == 1 && mail == sites("HTTP://WWW.EXAMPLE.COM:80/b?c#d"))
    #expect(sites("https://a.co.uk") == sites("https://b.co.uk"))       // Too coarse on purpose: these wait.
    #expect(sites("http://localhost:1") == sites("http://localhost:2"))
    #expect(sites("https://shop.test","https://mail.example.com")?.isSuperset(of:mail!) == true)
    #expect(sites("https://shop.test","about:blank") == sites("https://shop.test"))
    for unknown in [nil,"","about:blank","file:///a.html","data:text/html,x","https:///x","mail.example.com","blob:https://mail.example.com/1"] {
        #expect(sites(unknown) == nil)
        if unknown != "about:blank" { #expect(sites("https://shop.test",unknown) == nil) }
    }
}
