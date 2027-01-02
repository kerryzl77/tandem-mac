import ApplicationServices
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput

@MainActor private final class ActionSink: EventPoster {
    var activations = 0
    func post(_ event: OSEvent) {
        if event.kind == .mouseDown || event.kind == .keyDown { activations += 1 }
    }
}

private let surface = DisplayGeometry(id:9,x:0,y:0,widthPt:80,heightPt:80,scale:1)
private let mapping = Mapping(shotW:80,shotH:80,display:surface)
private func proposal(key:Bool,tag:String?) throws -> Act {
    let action:[String:Any] = key ? ["do":"key","chord":"return"] : ["do":"click","x":30,"y":20]
    var object:[String:Any] = ["frame_id":"frame","commands":[action]]
    if let tag { object["review"] = tag }
    if tag == "routine_send" {
        object["send"] = ["recipient":"Robin","authority":"ordinary","kind":"message"]
    }
    return try JSONDecoder().decode(Act.self,from:JSONSerialization.data(withJSONObject:object))
}

@MainActor private func surfaceBridge(_ sink:ActionSink, label:String, key:Bool,
                                      field:String = "", value:String? = nil) -> ToolBridge {
    let bridge = ToolBridge(executor:Executor(testSink:sink),layout:{[surface]},front:{34},appName:{"Desk"},
        targetAt:{ _ in ClickTarget(app:"Desk",window:"Team Chat",role:"AXButton",label:label,windowID:7) },
        messageField:{ _ in !field.isEmpty },focus:{
            if !field.isEmpty { return ("AXTextArea",field,"Team Chat") }
            return key ? ("AXButton",label,"Team Chat") : ("AXGroup","","Team Chat")
        },draft:{ value })
    bridge.record(id:"frame",mapping:mapping)
    return bridge
}

// Money and deletion words decide nothing. The model declares them ("explicit"), and only then does
// the card ask Yes or No. The same control declared otherwise takes the ordinary card.
@MainActor @Test(arguments:["Place order","Buy now","Confirm payment","Transfer money","Donate","Subscribe",
                            "Submit payment","Send payment","Remove","Erase","Move to Trash","Empty Trash",
                            "Discard","Pagar","Eliminar","Pay","Send money","Delete","Purchase subscription",
                            "Confirm deletion","Remove selected records","支付","删除"], [false,true])
func actualFinancialAndDeletionControls(label:String,key:Bool) async throws {
    for tag in [nil,"routine_send","countdown","explicit"] {
        let sink = ActionSink(), bridge = surfaceBridge(sink,label:label,key:key)
        let act = try proposal(key:key,tag:tag)
        #expect((act.review == .explicit) == (tag == "explicit"))
        if tag != nil {
            #expect(await bridge.run(act).results == [.confirm])
            #expect(sink.activations == 0)
        } else {   // Without a declaration the same control is pressed at once. Only a click on a button with one of
                   // the listed words has the ordinary card, never the question (SPEC 1.12).
            let direct = ActionSink(), card = !key && ["Submit payment","Send payment","Pay","Send money","Delete",
                                                       "Purchase subscription","支付","删除"].contains(label)
            #expect(await surfaceBridge(direct,label:label,key:key).run(act).results == [card ? .confirm : .ok])
            #expect(direct.activations == (card ? 0 : 1))
        }
        let decision = await bridge.review(act,inspectMessage:true) { question,_ in
            #expect(question.contains(label))
            #expect(!bridge.reviewSecurityApproval)
            if tag == "explicit" { #expect(!bridge.isSubmission(act)) }
            return false
        }
        #expect(decision == .declined && sink.activations == 0)
        let yes = await bridge.review(act,inspectMessage:true) { _,_ in true }
        #expect(yes == .approved)
        #expect(await bridge.run(act,confirmed:true).results == [.ok])
        #expect(sink.activations == 1)
        #expect(await bridge.run(act,confirmed:true).results == [.stale])
        #expect(sink.activations == 1)
    }
}

@MainActor @Test(arguments:["Send email","Send now","Send anyway","Reply all","Submit","Publish","Post comment",
                            "Post","Comment","Enviar","Send feedback","Send (⌘Enter)","Send message privately",
                            "Publish update","Submit reply","Send ‪(⌘Enter)‬","↗",""], [false,true])
func requestedOrdinaryControls(label:String,key:Bool) async throws {
    let sink = ActionSink(), bridge = surfaceBridge(sink,label:label,key:key)
    let act = try proposal(key:key,tag:"routine_send")
    let result = await bridge.review(act,inspectMessage:true) { _,_ in
        #expect(!bridge.reviewSecurityApproval)
        return bridge.isSubmission(act)
    }
    #expect(result == .approved)
    if result == .approved { #expect(await bridge.run(act,confirmed:true).results == [.ok]) }
    #expect(sink.activations == 1)
}

@MainActor @Test(arguments:["Allow","Authorize","Approve","Grant access","Allow once","Sign in","Log in",
                            "Connect account","Approve sign-in","Authorize application","Grant permissions"], [false,true])
func protectedControlsCannotBeTimed(label:String,key:Bool) async throws {
    // The system's own dialog belongs to the user. The same words on an app's button do not make one.
    for (system,tag) in [true,false].flatMap({ system in [nil,"routine_send","countdown","explicit"].map { (system,$0) } }) {
        let sink = ActionSink(), bridge = surfaceBridge(sink,label:label,key:key)
        bridge.readActivation = { _,_ in .init(label:label,protected:system) }
        let act = try proposal(key:key,tag:tag)
        if system { #expect(await bridge.run(act).results == [.confirm]) }
        let result = await bridge.review(act,inspectMessage:true) { _,_ in true }
        #expect(result == (system ? .invalidated(.authority) : .approved))
        #expect(await bridge.run(act,confirmed:true).results == [system ? .stale : .ok])
        #expect(sink.activations == (system ? 0 : 1))
    }
}

@MainActor @Test(arguments:["Message Lee","Message to Andrea","Message Robin","Message Body","Message text",
                            "Message #design","Message @fern","Message A. Chen","Message",""])
func addressedEditorWithoutMatchingWindow(field:String) async throws {
    let sink = ActionSink(), bridge = surfaceBridge(sink,label:"Send",key:false,field:field,value:"Hello")
    let act = try proposal(key:false,tag:"routine_send")
    let form = ["Message Body","Message text","Message",""].contains(field)
    let result = await bridge.review(act,inspectMessage:true) { _,observed in
        // The card shows the address that was read. It is never compared with the model's.
        #expect(field.isEmpty ? observed == nil : observed?.destinationReliable == !form)
        return true
    }
    #expect(result == .approved)
    #expect(await bridge.run(act,confirmed:true).results == [.ok])
    #expect(sink.activations == 1)
}

@MainActor @Test(arguments:["security","system","defaultPay","changed","changedIdentity","stable","protectedOverPay","opaque"],
                 [false,true])
func observedReceivingControl(route:String,key:Bool) async throws {
    let sink = ActionSink()
    let bridge = surfaceBridge(sink,label:route == "protectedOverPay" ? "Pay" : "",key:key)
    var changed = false
    let first = AXUIElementCreateApplication(721)
    let second = AXUIElementCreateApplication(722)
    bridge.readActivation = { point,usesDefault in
        #expect((point == nil) == key && usesDefault == key)
        let system = route == "system" || route == "protectedOverPay"
        let control = changed && route == "changedIdentity" ? second : first
        let label = ["security":"Authorize","defaultPay":"Confirm payment","changed":changed ? "Delete" : "Send",
                     "changedIdentity":"Send","stable":"Publish"][route]
        return .init(control:control,label:label,protected:system)
    }
    let security = ["system","protectedOverPay"].contains(route)
    if security {
        let noTag = try proposal(key:key,tag:nil)
        #expect(await bridge.run(noTag).results == [.confirm])
        #expect(sink.activations == 0)
    }
    let act = try proposal(key:key,tag:"routine_send")
    let result = await bridge.review(act,inspectMessage:true) { question,_ in
        if route == "defaultPay" { #expect(question.contains("Confirm payment")) }
        #expect(bridge.reviewSecurityApproval == security)
        changed = true
        return true
    }
    #expect(result == (security ? .invalidated(.authority) : .approved))
    let dispatch = await bridge.run(act,confirmed:true)
    #expect(dispatch.results == [security ? .stale : .ok])
    #expect(sink.activations == (security ? 0 : 1))
}

@MainActor @Test(arguments:["Share project","Share document","Invite collaborators","Send invitation","Open","Allowances"])
func permittedOtherActionKeepsItsOwnAuthority(label:String) async throws {
    let sink = ActionSink(), bridge = surfaceBridge(sink,label:label,key:false)
    let act = try proposal(key:false,tag:"countdown")
    let result = await bridge.review(act,inspectMessage:true) { _,_ in
        #expect(!bridge.reviewSecurityApproval)
        return true
    }
    #expect(result == .approved)
    #expect(await bridge.run(act,confirmed:true).results == [.ok])
    #expect(sink.activations == 1)
}

@Test(arguments:["AXTitle","AXValue","AXDescription"])
func highestRiskAccessibleAttribute(key:String) {
    for effect in ["Confirm payment","Authorize","Move to Trash"] {
        var attributes = ["AXTitle":"Send","AXDescription":"Publish","AXValue":"Reply"]
        attributes[key] = effect
        #expect(DesktopSafety.controlLabel(role:"AXButton") { attributes[$0] } == effect)
    }
    #expect(DesktopSafety.controlLabel(role:"AXTextArea") { $0 == "AXValue" ? "Delete" : nil } == nil)
}

@MainActor @Test(arguments:["Message Lee","Message @Jules","Message Robin","Message Body","Message",""], [false,true])
func destinationEvidenceSurvivesUnreadableBody(field:String,key:Bool) async throws {
    let sink = ActionSink(), bridge = surfaceBridge(sink,label:"Send",key:key,field:field)
    let act = try proposal(key:key,tag:"routine_send")
    let reliable = !["Message Body","Message",""].contains(field)
    let result = await bridge.review(act,inspectMessage:true) { _,_ in
        // Shown on the card, whoever it names.
        #expect(bridge.reviewObservedRecipient == (reliable ? String(field.dropFirst(8)) : nil))
        return true
    }
    #expect(result == .approved)
    #expect(await bridge.run(act,confirmed:true).results == [.ok])
    #expect(sink.activations == 1)
}

@Test(arguments:["icon","sheet","parentDefault","windowDefault","noFocus","system","secureField","manual",
                 "cycle","empty","ordinaryTitle","disabledRole"])
func localActivationTree(route:String) {
    let returns = ["parentDefault","windowDefault","noFocus","secureField","manual"].contains(route)
    let roles = [0:"AXWindow",1:"AXSheet",2:"AXButton",3:"AXImage",4:"AXTextField",5:"AXButton"]
    let owner = [1:0,2:1,3:route == "cycle" ? 3 : 2,4:1,5:0]
    let hit:Int? = route == "noFocus" ? nil : route == "empty" ? 0 : returns || route == "disabledRole" ? 4 : 3
    let result = DesktopSafety.receivingControl(hit:hit,window:0,defaultButton:returns,
        role:{ roles[$0] ?? "" },parent:{ owner[$0] }, primary:{ item in
            if route == "parentDefault" && item == 1 { return 2 }
            return item == 0 ? 5 : nil
        },protected:{ item in
            let subrole = route == "system" && item == 0 ? "AXSystemDialog" :
                          route == "secureField" && item == 4 ? "AXSecureTextField" : ""
            return DesktopSafety.protectedSurface(role:roles[item] ?? "",subrole:subrole,
                protected:route == "manual" && item == 5) {
                // Whether a sheet or dialog is a sign-in. An ordinary window is not asked.
                (route == "sheet" && item == 1) || (route == "ordinaryTitle" && item == 0)
            }
        })
    let missing = ["cycle","empty","disabledRole"].contains(route)
    let expected:Int? = missing ? nil : returns && route != "parentDefault" ? 5 : 2
    #expect(result.control == expected)
    #expect(result.secure == ["sheet","system","secureField","manual"].contains(route))
}

@MainActor @Test(arguments:["Message Sky","Message @Rae","Message #project","Reply to Noor"])
func wrongObservedAddressCannotUseApproval(field:String) async throws {
    let sink = ActionSink(), bridge = surfaceBridge(sink,label:"Send email",key:false,field:field,value:"Ready")
    let act = try proposal(key:false,tag:"routine_send")
    // Another name on the field reaches the card and the user, and the press follows the card.
    let result = await bridge.review(act,inspectMessage:true) { _,message in
        #expect(message.map { field.hasSuffix($0.destination) } == true && message?.destination != "Robin")
        return true
    }
    #expect(result == .approved)
    #expect(await bridge.run(act,confirmed:true).results == [.ok])
    #expect(await bridge.run(act,confirmed:true).results == [.stale])
    #expect(sink.activations == 1)
}

// With no effect declared and nothing that says it sends, the press is the model's own.
@MainActor @Test(arguments:["Authorize","Buy","Move to Trash","Confirm payment","Grant access"])
func riskSurvivesMissingSecondaryRead(label:String) async throws {
    let sink = ActionSink()
    let bridge = ToolBridge(executor:Executor(testSink:sink),layout:{[surface]},front:{34},
        targetAt:{ _ in ClickTarget(app:"Desk",window:"Board",role:"AXButton",label:label,windowID:7) })
    bridge.record(id:"frame",mapping:mapping)
    let act = try proposal(key:false,tag:nil)
    #expect(await bridge.run(act).results == [.ok])
    #expect(sink.activations == 1)
}

@MainActor @Test(arguments:["Send email","Reply all","Publish update","Post comment","Send message","Share project","Confirm booking"])
func timerRespectsVisibleComposer(label:String) async throws {
    let sink = ActionSink(), bridge = surfaceBridge(sink,label:label,key:false,field:"Message Sky",value:"Latest draft")
    let act = try proposal(key:false,tag:"countdown")
    let expected = !["Share project","Confirm booking"].contains(label)
    let result = await bridge.review(act,inspectMessage:true) { _,message in
        #expect(bridge.isSubmission(act) == expected)
        if expected {
            #expect(message?.text == "Latest draft")
            #expect(bridge.reviewObservedRecipient == "Sky")
        }
        return false
    }
    #expect(result == .declined && sink.activations == 0)
}

// The button that gets the click counts, by its own name, also when the point lies on an icon or a text inside it.
// Another control with the same name, a button beside it and the window's title do not.
@Test(arguments:["Send","Reply","View post history","Reply settings","发送","Delete","Pay","支付","Archive"],
      ["button","icon in it","menu item","link","field","beside it","window"])
func onlyTheClickedButtonsOwnNameCounts(label:String,place:String) {
    // 0 window, 1 group, 2 the named control, 3 icon in it, 4 another button.
    let role = ["menu item":"AXMenuItem","link":"AXLink","field":"AXTextArea","window":"AXGroup"][place] ?? "AXButton"
    func read(_ node:Int, _ key:String) -> String {
        switch (node,key) {
        case (0,"AXRole"): "AXWindow"
        case (0,"AXTitle"): label
        case (1,"AXRole"): "AXGroup"
        case (2,"AXRole"): role
        case (2,"AXTitle"): place == "window" ? "" : label
        case (3,"AXRole"): "AXImage"
        case (4,"AXRole"): "AXButton"
        case (4,"AXTitle"): "More"
        case (4,"AXHelp"): "Send"
        default: ""
        }
    }
    let hit = place == "icon in it" ? 3 : place == "beside it" ? 4 : 2
    let found = DesktopSafety.sendButton(hit:hit,window:0,parent:{ [1:0,2:1,3:2,4:1][$0] },read:read)
    #expect(found == (["button","icon in it"].contains(place) && label != "Archive"))
}

// A row can itself be a button that quotes a message. A control of its own inside it takes the click, so the row's
// name opens no card there. An image or a text inside the row presses the row.
@Test(arguments:["AXCheckBox","AXPopUpButton","AXRadioButton","AXMenuButton","AXTextArea","AXLink","AXImage","AXStaticText"])
func aControlInsideANamedRowTakesItsOwnClick(role:String) {
    func read(_ node:Int, _ key:String) -> String {
        switch (node,key) {
        case (1,"AXRole"): "AXButton"
        case (1,"AXTitle"): "Robin: please reply today"
        case (2,"AXRole"): role
        case (2,"AXTitle"): "Select"
        default: ""
        }
    }
    #expect(DesktopSafety.sendButton(hit:2,window:0,parent:{ [1:0,2:1][$0] },read:read) == ["AXImage","AXStaticText"].contains(role))
    #expect(DesktopSafety.sendButton(hit:1,window:0,parent:{ [1:0][$0] },read:read))
}

@MainActor @Test(arguments:["Add a comment","Post text","Reply","Send","评论","本文"],["AXTextArea","AXTextField"])
func editorFocusIsNotSubmission(label:String,role:String) {
    let input = ["AXRole":role,"AXDescription":label,"AXTitle":label,"AXValue":"Send"]
    #expect(!DesktopSafety.sendLikeControl { input[$0] })
}
