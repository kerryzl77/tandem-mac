import Testing
@testable import TandemCore
import TandemInput

@MainActor private final class ControlSink: EventPoster {
    var clicks = 0
    func post(_ event: OSEvent) throws {
        if event.kind == .mouseDown { clicks += 1 }
    }
}

@MainActor @Test(arguments: ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"])
func editingTextDoesNotActivateASensitiveControl(role: String) async {
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let sink = ControlSink()
    let bridge = ToolBridge(executor: TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{ 1 },
        messageField:{ _ in true }, sendLike: { point in
            let field = point.x == 10
            return DesktopSafety.sendLikeControl { key in
                if key == "AXRole" { return field ? role : "AXButton" }
                guard key == "AXValue" else { return nil }
                if field { Issue.record("A click read the draft as a control label") }
                return "Send the reply"
            }
        })
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let click = Act(frameID:"f",commands:[.click(x:10,y:10,button:.left,count:1)])
    let edit = await bridge.run(click)
    #expect(edit.results == [.ok])
    #expect(sink.clicks == 1)

    let submit = await bridge.run(Act(frameID:"f",commands:[.key(["return"])]))
    #expect(submit.results == [.confirm])
    let send = await bridge.run(Act(frameID:"f",commands:[.click(x:50,y:10,button:.left,count:1)]))
    #expect(send.results == [.confirm])
    #expect(sink.clicks == 1)
}

@Test(arguments: ["AXButton", "AXMenuItem", "AXUnknown", "AXGroup", "AXStaticText", ""])
func sensitiveControlsKeepTheirReview(role: String) {
    for attribute in ["AXTitle", "AXDescription", "AXValue"] {
        let attributes = ["AXRole":role, attribute:"Pay now"]
        #expect(DesktopSafety.sendLikeControl { attributes[$0] })
    }
}
