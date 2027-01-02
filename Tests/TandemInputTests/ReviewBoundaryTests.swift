import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput

@MainActor private final class Receiver: EventPoster {
    var events = [OSEvent]()
    func post(_ event: OSEvent) throws { events.append(event) }
}

private let display = DisplayGeometry(id:11,x:0,y:0,widthPt:100,heightPt:100,scale:1)
private let geometry = Mapping(shotW:100,shotH:100,display:display)

private func proposed(_ chord:String? = nil, tagged:Bool = true) throws -> Act {
    var command: [String:Any] = ["do":"click","x":50,"y":30]
    if let chord { command = ["do":"key","chord":chord] }
    var wire:[String:Any] = ["commands":[command],"frame_id":"now"]
    if tagged {
        wire["review"] = "routine_send"
        wire["send"] = ["kind":"message","authority":"ordinary","recipient":"Robin","body":"Plan"]
    }
    return try JSONDecoder().decode(Act.self,from:JSONSerialization.data(withJSONObject:wire))
}

// The label on the control decides nothing. The card shows it and the model's own tag picks the path.
@MainActor @Test(arguments:["Send money","Pay","Delete","Allow","Grant access","Send and delete",
                           "Post","Comment","Send (⌘Enter)","Enviar","↗","Send",""])
func reviewedControlOverridesTag(label:String) async throws {
    let sink = Receiver()
    let bridge = ToolBridge(executor:Executor(testSink:sink),layout:{[display]},front:{11},appName:{"Workspace"},
        targetAt:{ _ in ClickTarget(app:"Workspace",window:"Board",role:"AXButton",label:label,windowID:8) },
        messageField:{ _ in true },focus:{ ("AXTextArea","Message Body","Board") },draft:{ "Plan" })
    bridge.record(id:"now",mapping:geometry)
    let act = try proposed()
    let result = await bridge.review(act,inspectMessage:true) { question,_ in
        if !label.isEmpty { #expect(question.contains(label)) }
        #expect(!bridge.reviewSecurityApproval && bridge.isSubmission(act))
        return true
    }
    #expect(result == .approved)
    #expect(await bridge.run(act,confirmed:true).results == [.ok])
    #expect(await bridge.run(act,confirmed:true).results == [.stale])
    #expect(sink.events.filter { $0.kind == .mouseDown }.count == 1)
}

@MainActor @Test(arguments:["cmd+delete","cmd+w","cmd+q","cmd+shift+d","cmd+return","return","cmd+shift+w","forwarddelete"])
func reviewedShortcutOverridesTag(chord:String) async throws {
    let sink = Receiver()
    let bridge = ToolBridge(executor:Executor(testSink:sink),layout:{[display]},front:{11},
        focus:{ ("AXTextArea","Message Robin","Robin") })
    bridge.record(id:"now",mapping:geometry)
    let act = try proposed(chord)
    let result = await bridge.review(act,inspectMessage:true) { question,_ in
        #expect(question.contains(chord))
        #expect(!bridge.reviewSecurityApproval && bridge.isSubmission(act))
        return true
    }
    #expect(result == .approved)
    #expect(await bridge.run(act,confirmed:true).results == [.ok])
    #expect(sink.events.contains { $0.kind == .keyDown })
}

@MainActor @Test(arguments:["AXTextField","AXTextArea","AXComboBox","AXSearchField"])
func focusThenSubmission(role:String) async throws {
    let sink = Receiver()
    var focused = false
    let bridge = ToolBridge(executor:Executor(testSink:sink),layout:{[display]},front:{11},
        targetAt:{ _ in ClickTarget(app:"Space",window:"Room",role:focused ? "AXButton" : role,
                                    label:focused ? "Send" : "Message",windowID:8) })
    var reviews = [Bool]()
    for index in 0...1 {
        bridge.record(id:"now",mapping:geometry)
        let act = try proposed()
        let decision = await bridge.review(act,inspectMessage:true) { _,_ in
            reviews.append(bridge.isSubmission(act))
            return true
        }
        #expect(decision == .approved)
        #expect(await bridge.run(act,confirmed:true).results == [.ok])
        focused = index == 0
    }
    #expect(reviews == [false,true])
    #expect(sink.events.filter { $0.kind == .mouseDown }.count == 2)
}

@MainActor @Test(arguments:["localized","icon","otherWindow","field","unrelated","public","comment"])
func unclassifiedComposerAction(route:String) async throws {
    let sink = Receiver()
    let role = route == "field" ? "AXTextArea" : "AXButton"
    let label = ["icon":"","public":"Post","comment":"Comment"][route] ?? "Enviar"
    let bridge = ToolBridge(executor:Executor(testSink:sink),layout:{[display]},front:{11},appName:{"Workspace"},
        targetAt:{ _ in ClickTarget(app:"Workspace",window:route == "otherWindow" ? "Elsewhere" : "Board",
                                    role:role,label:label,windowID:8) },
        messageField:{ _ in route != "unrelated" },focus:{ ("AXTextArea","Message to Sky","Board") },
        draft:{ "Plan" })
    bridge.record(id:"now",mapping:geometry)
    let act = try proposed(tagged:false)
    #expect(!bridge.isSubmission(act))
    // Without a declaration only the known name of the clicked button opens a card (SPEC 1.12). Return never does.
    let card = ["public","comment"].contains(route)
    #expect(await bridge.run(act).results == [card ? .confirm : .ok])
    #expect(sink.events.filter { $0.kind == .mouseDown }.count == (card ? 0 : 1))
    #expect(await bridge.run(try proposed("return",tagged:false)).results == [.ok])
    if card {
        #expect(await bridge.review(act,inspectMessage:true) { _,_ in true } == .approved)
        #expect(await bridge.run(act,confirmed:true).results == [.ok])
        #expect(sink.events.filter { $0.kind == .mouseDown }.count == 1)
    }
}

@MainActor @Test(arguments:["direct","corroborated","form","missing","ownerSwitched","labelSwitched",
                           "newConflict","newDraft","lost","unchanged","unknown"])
func observedAddressAndDraft(route:String) async throws {
    let sink = Receiver()
    var label = ["direct":"Reply to Dana","corroborated":"Message Dana","form":"Message Body",
                 "missing":"","newConflict":"" ][route] ?? "Message to Robin"
    var owner:pid_t = 11
    var text:String? = ["newDraft","unknown"].contains(route) ? nil : "Plan"
    let window = route == "corroborated" ? "Dana" : "Board"
    let bridge = ToolBridge(executor:Executor(testSink:sink),layout:{[display]},front:{11},appName:{"Workspace"},
        targetAt:{ _ in
            var hit = ClickTarget(app:"Workspace",window:window,role:"AXButton",label:"Send",windowID:8)
            hit.ownerPID = owner
            return hit
        },messageField:{ _ in true },focus:{ ("AXTextArea",label,window) },draft:{ text },
        validate:{ event in
            if event.kind == .mouseMove {
                if route == "ownerSwitched" { owner = 12 }
                if route == "labelSwitched" || route == "newConflict" { label = "Message to Dana" }
                if route == "newDraft" { text = "Changed" }
                if route == "lost" { text = nil }
            }
        })
    bridge.record(id:"now",mapping:geometry)
    let act = try proposed()
    let decision = await bridge.review(act,inspectMessage:true) { _,message in
        #expect(bridge.reviewFieldLabel == (label.isEmpty ? nil : label))
        if let text {
            #expect(message?.text == text)
            #expect(message?.destinationReliable == !["form","missing","newConflict"].contains(route))
        } else { #expect(message == nil) }
        return true
    }
    // The card shows the address and the draft. A change after it is the model's to read.
    #expect(decision == .approved)
    #expect(await bridge.run(act,confirmed:true).results == [.ok])
    #expect(sink.events.filter { $0.kind == .mouseDown }.count == 1)
}

@Test(arguments:["AXTextField","AXSearchField","AXComboBox","AXTextArea","AXButton","AXSlider"])
func editCapabilityIsSeparateFromMultiline(role:String) {
    #expect(DesktopSafety.supportsEdit(role:role,allowSingleLine:false) == (role == "AXTextArea"))
    let editable = !["AXButton","AXSlider"].contains(role)
    #expect(DesktopSafety.supportsEdit(role:role,allowSingleLine:true) == editable)
}

@Test(arguments:["url","name","remote","unrelated","textOnly","missing"])
func attachmentReaderUsesOnlyLocalEvidence(route:String) {
    var chip = ["AXRole":"AXButton","AXDescription":"Remove attachment Report.pdf"]
    switch route {
    case "url": chip["AXURL"] = "file:///tmp/Report%202.pdf"
    case "name": chip["AXFilename"] = "/tmp/Other.pdf"
    case "remote": chip["AXURL"] = "https://example.test/File.pdf"
    case "unrelated": chip = ["AXRole":"AXImage","AXDescription":"Profile","AXFilename":"avatar.png"]
    case "missing": chip = [:]
    default: break
    }
    let result = DesktopSafety.attachment { chip[$0] }
    #expect(result?.fileName == ["url":"Report 2.pdf","name":"Other.pdf"][route])
    #expect((result != nil) == !["unrelated","missing"].contains(route))
}

@Test(arguments:["nested","duplicate","otherEditor","shortcut","danger","value","empty","custom"])
func sanitizedComposerControls(route:String) {
    let button = ["AXRole":"AXButton","AXTitle":route == "shortcut" ? "Send (⌘Enter)" : "Send",
                  "AXDescription":route == "danger" ? "Pay now" : "",
                  "AXValue":route == "value" ? "Delete" : ""]
    let field = ["AXRole":"AXTextArea","AXValue":"Send money"]
    var nodes = [0:["AXRole":"AXGroup"],1:field,2:["AXRole":"AXToolbar"],3:button,4:button,5:field]
    var edges = [0:[1,2],2:[3]]
    if route == "duplicate" { edges[2]?.append(4) }
    if route == "otherEditor" { edges[0]?.append(5) }
    if route == "empty" { nodes[3] = ["AXRole":"AXButton"] }
    if route == "custom" { nodes[3] = ["AXRole":"AXButton","AXTitle":"Enviar"] }
    func role(_ id:Int) -> String { nodes[id]?["AXRole"] ?? "" }
    func label(_ id:Int) -> String? { DesktopSafety.controlLabel(role:role(id)) { nodes[id]?[$0] } }
    #expect(label(1) == nil)
    let found = DesktopSafety.submissionControl(field:1,parent:{ $0 == 1 ? 0 : nil },
        children:{ edges[$0] ?? [] },role:role,action:{ id in
            guard let name = label(id), DesktopSafety.submissionLabel(DesktopSafety.actionName(name),includingPublic:true)
                else { return nil }
            return name
        })
    #expect((found?.0 == 3) == ["nested","shortcut"].contains(route))
    #expect(label(3) == ["shortcut":"Send (⌘Enter)","danger":"Pay now","value":"Delete","empty":nil,"custom":"Enviar"][route,default:"Send"])
}

@MainActor @Test(arguments:["escape","duringTyping","otherKey","unhandled","synthetic","repeat"])
func onlyReviewEscapeIsConsumed(route:String) async throws {
    let input = TandemInput.Executor(testSink:Receiver())
    var observations = 0
    input.panelInput = { _ in observations += 1; return route != "unhandled" }
    let bridge = ToolBridge(executor:input,layout:{[display]},front:{11})
    bridge.record(id:"now",mapping:geometry)
    let key = route == "otherKey" ? Keys.codes["a"] : Keys.escapeKeyCode
    var down = ObservedInput(kind:.keyDown,keyCode:key,userData:route == "synthetic" ? InputTag.value : 0,time:1)
    let up = ObservedInput(kind:.keyUp,keyCode:key,userData:down.userData,time:1.1)
    let consumed = route == "escape" || route == "repeat"
    if route == "duringTyping" { #expect(!input.consumeReviewEscape(down)) }
    else {
        let act = try proposed()
        let result = await bridge.review(act,inspectMessage:true) { _,_ in
            #expect(input.consumeReviewEscape(down) == consumed)
            return false
        }
        #expect(result == .declined)
    }
    if route == "repeat" {
        down.repeated = true
        #expect(input.consumeReviewEscape(down))
    }
    #expect(input.consumeReviewEscape(up) == consumed)
    #expect(!input.consumeReviewEscape(up))
    #expect(observations == (route == "synthetic" ? 0 : route == "repeat" ? 4 : 3))
    #expect((input.generation != 0) == (route == "unhandled"))
}

@Test(arguments:["Allow","Allow once","Grant access","Allowance","Enviar","Invite","Post",""])
func controlPermissionEvidence(label:String) {
    // An ordinary control with such a word is ordinary. The system's own dialog is not.
    #expect(DialogTree(kind:"window",title:label,button:label).secure == false)
    #expect(DialogTree(kind:"sheet",title:label,button:label).secure == false)
    #expect(DialogTree(kind:"system",title:label,button:label).secure)
    #expect(DesktopSafety.securityDialog(subrole:"AXSystemDialog"))
    #expect(!DesktopSafety.securityDialog(subrole:"AXStandardWindow"))
    let input = ["AXRole":"AXTextField","AXValue":label]
    #expect(!DesktopSafety.sendLikeControl { input[$0] })
}

@MainActor @Test(arguments:["Send money","Delete","Grant access","Allow","Send","Enviar","Comment","Post"])
func focusedButtonReceivesReturn(label:String) async throws {
    let sink = Receiver()
    let bridge = ToolBridge(executor:Executor(testSink:sink),layout:{[display]},front:{11},
        focus:{ ("AXButton",label,"Space") })
    bridge.record(id:"now",mapping:geometry)
    let act = try proposed("return")
    let result = await bridge.review(act,inspectMessage:true) { question,_ in
        #expect(question.contains(label) && question.contains("return"))
        #expect(!bridge.reviewSecurityApproval && bridge.isSubmission(act))
        return true
    }
    #expect(result == .approved)
    #expect(await bridge.run(act,confirmed:true).results == [.ok])
    #expect(sink.events.filter { $0.kind == .keyDown }.count == 1)
}

// Nine ordinary variations and two files that change under the press. Use the same
// attachment extractor for sanitized data as the live accessibility reader.
@MainActor @Test(arguments:["empty","unreadable","localized","decorated","group","key","shortcut","icon","missing",
                           "replaced","removed"])
func attachmentOnlyActivation(route:String) async throws {
    let sink = Receiver()
    let label = ["localized":"Enviar","decorated":"Send (⌘Enter)","icon":"↗"][route] ?? "Send"
    var file:String? = route == "missing" ? nil : "Ticket.pdf"
    let bridge = ToolBridge(executor:Executor(testSink:sink),layout:{[display]},front:{11},appName:{"Mail"},
        targetAt:{ _ in ClickTarget(app:"Mail",window:"Compose",role:route == "group" ? "AXGroup" : "AXButton",
                                    label:label,windowID:21) },
        messageField:{ _ in true },focus:{ ("AXTextArea","Message Body","Compose") },
        draft:{ route == "unreadable" ? nil : "" },
        validate:{ event in
            if event.kind == .mouseMove {
                if route == "replaced" { file = "Other.pdf" }
                if route == "removed" { file = nil }
            }
        })
    bridge.readAttachments = {
        guard let file else { return [] }
        let chip = ["AXRole":"AXButton","AXDescription":"Remove attachment","AXFilename":file]
        return [DesktopSafety.attachment { chip[$0] }].compactMap { $0 }
    }
    bridge.record(id:"now",mapping:geometry)
    let chord = ["key":"return","shortcut":"cmd+shift+d"][route]
    let click:[String:Any] = ["do":"click","x":50,"y":30]
    let command:[String:Any] = chord.map { ["do":"key","chord":$0] } ?? click
    let wire:[String:Any] = ["commands":[command],"frame_id":"now","review":"routine_send",
                             "send":["kind":"attachment","authority":"ordinary","recipient":"Rae"]]
    let act = try JSONDecoder().decode(Act.self,from:JSONSerialization.data(withJSONObject:wire))
    let decision = await bridge.review(act,inspectMessage:true) { _,message in
        #expect(message == nil)
        #expect(bridge.reviewFileNames == (file.map { [$0] } ?? []))
        return bridge.isSubmission(act)
    }
    #expect(decision == .approved)
    let result = await bridge.run(act,confirmed:true)
    #expect(result.results == [.ok])
    let activated = sink.events.filter { $0.kind == .mouseDown || ($0.kind == .keyDown && !Keys.isModifier($0.key ?? "")) }
    #expect(activated.count == 1)
}

@MainActor @Test(arguments:["embedding","isolate","marks","plain","payment","deletion","suffix","invalid","changed","markChanged"])
func shortcutDisplayPreservesAction(route:String) async throws {
    let sink = Receiver()
    let shortcut = "(⌘Enter)"
    let formatted = "\u{202A}" + shortcut + "\u{202C}"
    var label = switch route {
    case "plain": "Send " + shortcut
    case "marks": "Send \u{200f}" + shortcut + "\u{200f}"
    case "isolate": "Send \u{2068}" + shortcut + "\u{2069}"
    case "payment": "Send money " + formatted
    case "deletion": "Send and delete " + formatted
    case "suffix": "Send " + formatted + " then delete"
    case "invalid": "Send \u{202A}(transfer)\u{202C}"
    default: "Send " + formatted
    }
    let bridge = ToolBridge(executor:Executor(testSink:sink),layout:{[display]},front:{11},
        targetAt:{ _ in ClickTarget(app:"Office",window:"Draft",role:"AXButton",label:label,windowID:5) },validate:{ event in
            if event.kind == .mouseMove {
                if route == "changed" { label = "Pay " + formatted }
                if route == "markChanged" { label = "Send " + shortcut }
            }
        })
    bridge.record(id:"now",mapping:geometry)
    let act = try proposed()
    let answer = await bridge.review(act,inspectMessage:true) { _,_ in
        #expect(bridge.isSubmission(act))
        return true
    }
    #expect(answer == .approved)
    #expect(await bridge.run(act,confirmed:true).results == [.ok])
    #expect(sink.events.filter { $0.kind == .mouseDown }.count == 1)
}

// An address or a draft that becomes readable after the card opened, whoever and whatever it
// names, leaves the approved press alone. The model reads it in the next picture.
@MainActor @Test(arguments:["recheck","dispatch","hover","key"],
                 ["match","mismatch","permitted","private","opaque","empty"])
func lateApprovalEvidence(phase:String, route:String) async throws {
    let sink = Receiver()
    let key = phase == "key"
    let address = route == "match" || route == "mismatch"
    let restricted = "非公開・Δ"
    let field = route == "match" ? "发送给林" : "发送给张"
    let value: String? = switch route {
    case "permitted": "مرحباً"
    case "private": restricted
    case "opaque": nil
    default: ""
    }
    var visible = false
    let bridge = ToolBridge(executor:Executor(testSink:sink),layout:{[display]},front:{11},appName:{"Studio"},
        targetAt:{ _ in ClickTarget(app:"Studio",window:"Inbox",role:"AXButton",label:"↗",windowID:8) },
        messageField:{ _ in true },focus:{ ("AXTextArea",visible && address ? field : "","Inbox") },
        draft:{ address ? "" : (visible ? value : nil) },validate:{ event in
            if phase == "hover" && event.kind == .mouseMove || key && event.kind == .keyDown { visible = true }
        })
    bridge.record(id:"now",mapping:geometry)
    let command:[String:Any] = key ? ["do":"key","chord":"return"] : ["do":"click","x":50,"y":30]
    let wire:[String:Any] = ["commands":[command],"frame_id":"now","review":"routine_send"]
    let act = try JSONDecoder().decode(Act.self,from:JSONSerialization.data(withJSONObject:wire))
    let decision = await bridge.review(act,inspectMessage:true) { _,preview in
        #expect(preview == nil && bridge.reviewObservedRecipient == nil)
        if phase == "recheck" { visible = true }
        return true
    }
    #expect(decision == .approved)
    if phase == "dispatch" { visible = true }
    #expect(await bridge.run(act,confirmed:true).results == [.ok])
    #expect(visible)
    #expect(sink.events.filter { $0.kind == .mouseDown || $0.kind == .keyDown }.count == 1)
}

// The address may appear as the panel closes and the body only on key down. Neither holds the
// approved key, and it goes out once.
@MainActor @Test(arguments:["allowed","private","replaced","lost","late","unpaired"])
func lateApprovalBindsNewFacts(route:String) async throws {
    let sink = Receiver()
    var label = ""
    var text:String?
    let bridge = ToolBridge(executor:Executor(testSink:sink),layout:{[display]},front:{11},appName:{"Studio"},
        messageField:{ _ in route != "unpaired" },focus:{ ("AXTextArea",label,"Inbox") },
        draft:{ text },validate:{ event in
            guard event.kind == .keyDown else { return }
            if route == "replaced" { label = "Message Kai" }
            if route == "lost" { label = "" }
            text = route == "allowed" ? "À bientôt" : "Απόρρητο"
        })
    bridge.record(id:"now",mapping:geometry)
    let raw = #"{"frame_id":"now","commands":[{"do":"key","chord":"return"}],"review":"routine_send"}"#
    let act = try JSONDecoder().decode(Act.self,from:Data(raw.utf8))
    let decision = await bridge.review(act,inspectMessage:true) { _,_ in
        if route != "late" { label = "Message Renée" }
        return true
    }
    #expect(decision == .approved)
    if route == "late" { label = "Message Renée" }
    #expect(await bridge.run(act,confirmed:true).results == [.ok])
    #expect(await bridge.run(act,confirmed:true).results == [.stale])
    #expect(text != nil && sink.events.filter { $0.kind == .keyDown }.count == 1)
}

@MainActor @Test(arguments:["payment","deletion","external","security","unknown","bad","mixed","none"])
func declaredEffectCannotBorrowApproval(_ route:String) async throws {
    let sink = Receiver()
    let bridge = ToolBridge(executor:Executor(testSink:sink),layout:{[display]},front:{11},appName:{"Studio"},
        targetAt:{ _ in ClickTarget(app:"Studio",window:"Workspace",role:"AXButton",label:"K7",windowID:5) },
        messageField:{ _ in false },focus:{ ("AXGroup","","Workspace") },draft:{nil})
    bridge.record(id:"now",mapping:geometry)
    func packet(_ effect:String) throws -> Act {
        var raw:[String:Any] = ["frame_id":"now","effect":effect,
                                "commands":[["do":"click","x":50,"y":30]]]
        if effect == "mixed" { raw["effect"] = "payment"; raw["review"] = "countdown" }
        return try JSONDecoder().decode(Act.self,from:JSONSerialization.data(withJSONObject:raw))
    }
    let original = try packet("payment")
    let reviewed = await bridge.review(original,inspectMessage:true) { _,_ in true }
    try #require(reviewed == .approved)
    _ = await bridge.run(try packet(route),confirmed:true)
    _ = await bridge.run(original,confirmed:true)
    #expect(sink.events.filter { $0.kind == .mouseDown }.count == (route == "payment" ? 1 : 0))
}
