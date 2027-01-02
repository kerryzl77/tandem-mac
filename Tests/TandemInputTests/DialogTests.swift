import AppKit
import Testing
@testable import TandemCore
@testable import TandemInput

// A dialog as accessibility shows it: 0 window, 1 sheet or dialog, 2 action button, 3 Cancel, 4 group, 5 field in it,
// 6 name field in it.
struct DialogTree {
    var kind = "sheet", title = "", button = "OK", field = "AXTextField", program = "/Applications/Desk.app/Contents/MacOS/Desk"
    private func string(_ node: Int, _ key: String) -> String {
        switch (node,key) {
        case (0,"AXRole"): return "AXWindow"
        case (0,"AXSubrole"): return kind == "system" ? "AXSystemDialog" : kind == "alert" ? "AXAlert" : kind == "dialog" ? "AXDialog" : "AXStandardWindow"
        case (0,"AXTitle"), (1,"AXTitle"), (1,"AXDescription"): return title
        case (1,"AXRole"): return kind == "sheet" ? "AXSheet" : "AXGroup"
        case (2,"AXRole"), (3,"AXRole"): return "AXButton"
        case (2,"AXTitle"): return button
        case (3,"AXTitle"): return "Cancel"
        case (4,"AXRole"): return "AXGroup"
        case (5,"AXRole"), (6,"AXRole"): return "AXTextField"
        case (5,"AXSubrole"): return field == "AXSecureTextField" ? field : ""
        default: return ""
        }
    }
    private var surface: DesktopSafety.Surface<Int> {
        .init(string:string,child:{ node, key in
            switch key {
            case "AXParent": return [1:0,2:1,3:1,4:1,5:4,6:4][node]
            case "AXDefaultButton": return node < 2 ? 2 : nil
            case "AXCancelButton": return node == (kind == "sheet" ? 1 : 0) ? 3 : nil
            default: return nil
            }
        },children:{ [0:[1],1:[2,3,4],4:[5,6]][$0] ?? [] },hidden:{ $0 == 5 && field == "AXProtectedContent" },
          program:{ _ in program })
    }
    func receiver(_ hit: Int?, defaultButton: Bool) -> (control: Int?, secure: Bool) {
        DesktopSafety.receiver(hit:hit,window:hit == nil ? nil : 0,defaultButton:defaultButton,front:{ program },on:surface)
    }
    func takesText(_ hit: Int) -> Bool { surface.takesText(hit) }
    var secure: Bool { receiver(2,defaultButton:false).secure }
}

private let display = DisplayGeometry(id:3,x:0,y:0,widthPt:100,heightPt:100,scale:1)
private let grid = Mapping(shotW:100,shotH:100,display:display)

@MainActor private final class Posts: EventPoster {
    var events = [OSEvent]()
    func post(_ event: OSEvent) { events.append(event) }
    var presses: Int { events.filter { $0.kind == .mouseDown || $0.kind == .keyDown }.count }
}

// The action button is at 20,20, Cancel at 60,20 and the field at 90,20. The keyboard is on `focus`.
@MainActor private func bridge(_ tree: DialogTree, _ posts: Posts, focus: Int = 2) -> ToolBridge {
    let bridge = ToolBridge(executor:Executor(testSink:posts),layout:{ [display] },front:{ 5 },appName:{ "Desk" },
        targetAt:{ ClickTarget(app:"Desk",window:tree.title,role:"AXButton",label:$0.x < 40 ? tree.button : "Cancel",windowID:3) },
        messageField:{ _ in false },focus:{ ("AXButton",tree.button,tree.title) },draft:{ nil })
    bridge.readActivation = { point, usesDefault in
        let found = tree.receiver(point.map { $0.x < 40 ? 2 : $0.x < 80 ? 3 : 5 } ?? focus,defaultButton:usesDefault)
        return .init(protected:found.secure)
    }
    bridge.takesText = { tree.takesText(focus) }
    bridge.record(id:"f",mapping:grid)
    return bridge
}
@MainActor private let presses: [(String,[String:Any])] = [("click",["do":"click","x":20,"y":20]),("return",["do":"key","chord":"return"]),
                                                ("space",["do":"key","chord":"space"]),("cancel",["do":"click","x":60,"y":20])]
private func act(_ commands: [[String:Any]], _ effect: String = "none") throws -> Act {
    try JSONDecoder().decode(Act.self,from:JSONSerialization.data(withJSONObject:["frame_id":"f","effect":effect,"commands":commands]))
}

@MainActor @Test(arguments:["Approve invoice","Grant access to folder","Approve Q3 budget","Login items","Password hints",
                            "Allow comments","Authorize refund list","授权书"],["sheet","dialog"])
func aTitleWordBlocksNoOrdinaryDialog(title: String, kind: String) async throws {
    for (name,command) in presses {
        let posts = Posts(), desk = bridge(DialogTree(kind:kind,title:title,button:"Continue"),posts)
        #expect(await desk.run(try act([command])).results == [.ok],"\(name)")
        #expect(posts.presses == 1,"\(name)")
    }
}

private let programs = [
    "/System/Library/Frameworks/Security.framework/Versions/A/MachServices/SecurityAgent.bundle/Contents/MacOS/SecurityAgent",
    "/System/Library/Frameworks/LocalAuthentication.framework/Support/coreautha.bundle/Contents/MacOS/coreautha",
    "/System/Library/PrivateFrameworks/LocalAuthenticationUI.framework/Versions/A/XPCServices/LocalAuthenticationRemoteService.xpc/Contents/MacOS/LocalAuthenticationRemoteService",
    "/System/Library/CoreServices/AuthorizationPromptService.app/Contents/MacOS/AuthorizationPromptService",
    "/System/Library/CoreServices/UserNotificationCenter.app/Contents/MacOS/UserNotificationCenter",
    "/System/Library/PrivateFrameworks/UniversalAccess.framework/Versions/A/Resources/universalAccessAuthWarn.app/Contents/MacOS/universalAccessAuthWarn",
    "/System/Library/CoreServices/CoreServicesUIAgent.app/Contents/MacOS/CoreServicesUIAgent",
    "/System/Library/CoreServices/NetAuthAgent.app/Contents/MacOS/NetAuthAgent",
    "/System/Library/PrivateFrameworks/AuthKitUI.framework/Versions/A/Resources/AuthKitUIMacService.app/Contents/MacOS/AuthKitUIMacService",
    "/System/Library/PrivateFrameworks/AuthKitUI.framework/Versions/A/XPCServices/AKAuthorizationRemoteViewService.xpc/Contents/MacOS/AKAuthorizationRemoteViewService",
    "/System/Library/Frameworks/Security.framework/Versions/A/MachServices/authorizationhost.bundle/Contents/MacOS/authorizationhost",
    "/System/Library/PrivateFrameworks/AppleMediaServicesUIPaymentSheets.framework/Versions/A/XPCServices/AMSUIAuthenticationViewService_macOS.xpc/Contents/MacOS/AMSUIAuthenticationViewService_macOS",
    "/System/Library/PrivateFrameworks/PlatformSSO.framework/Support/PlatformSSOUIAgent.app/Contents/MacOS/PlatformSSOUIAgent",
]

// No title and no word says what it is, in any language.
@MainActor @Test(arguments:["system dialog","alert"] + programs)
func macOSSecurityBelongsToTheUser(what: String) async throws {
    let tree: DialogTree = switch what {
    case "system dialog": .init(kind:"system")
    case "alert": .init(kind:"alert")
    default: .init(kind:"window",button:"Allow",program:what)
    }
    for (name,command) in presses {
        for effect in ["none","external"] {
            let posts = Posts(), desk = bridge(tree,posts)
            let act = try act([command],effect)
            #expect(await desk.run(act).results == [.confirm],"\(name)")
            #expect(await desk.review(act,inspectMessage:true) { _,_ in true } == .invalidated(.authority),"\(name)")
            #expect(await desk.run(act,confirmed:true).results == [.stale],"\(name)")
            #expect(posts.presses == 0,"\(name)")
        }
    }
    // Shown after the card was answered, or by an app that the same act opened.
    let posts = Posts(), desk = bridge(tree,posts), read = desk.readActivation
    var asked = 0
    desk.readActivation = { asked += 1; return asked == 1 ? .init() : read($0,$1) }
    let late = await desk.run(Act(frameID:"f",commands:[.click(x:20,y:20,button:.left,count:1)]))
    #expect(late.results == [.failed] && late.note?.contains("belongs to the user") == true && posts.presses == 0)
}

// In an app's own dialog a press is the user's only when a password field and a sign-in title come together.
// The password field is theirs in every window. Cancel, as the dialog itself names it, always runs.
@MainActor @Test(arguments:["Encrypt PDF","Mail account settings","Sign in to Example","Approve invoice"],
                 ["none","AXSecureTextField","AXProtectedContent"])
func aPasswordFieldIsTheUsersAndTheRestOfTheDialogIsNot(title: String, password: String) async throws {
    for kind in ["sheet","dialog","window"] {
        let tree = DialogTree(kind:kind,title:title,button:"Continue",field:password == "none" ? "AXTextField" : password)
        let signIn = ["Sign in to Example","Approve invoice"].contains(title) && password != "none" && kind != "window"
        for (name,command) in presses {
            let posts = Posts(), desk = bridge(tree,posts), refused = signIn && name != "cancel"
            #expect(await desk.run(try act([command])).results == [refused ? .confirm : .ok],"\(name)")
            #expect(posts.presses == (refused ? 0 : 1),"\(name)")
            if refused { #expect(await desk.review(try act([command]),inspectMessage:true) { _,_ in true } == .invalidated(.authority)) }
        }
        // The keyboard on Cancel, then on the field, and a click into the field. Escape is Cancel from anywhere.
        for (focus,command,runs) in [(3,["do":"key","chord":"space"],true),(5,["do":"key","chord":"escape"],true),
                                     (5,["do":"key","chord":"return"],password == "none"),(5,["do":"key","chord":"space"],password == "none"),
                                     (5,["do":"click","x":90,"y":20],password == "none")] as [(Int,[String:Any],Bool)] {
            let posts = Posts(), desk = bridge(tree,posts,focus:focus)
            #expect(await desk.run(try act([command])).results == [runs ? .ok : .confirm],"\(focus) \(command)")
            #expect(posts.presses == (runs ? 1 : 0),"\(focus) \(command)")
        }
    }
}

// A space in the name field of a sign-in presses nothing. A line break there can press the dialog's button,
// a space on that button presses it, and the password field stays the user's.
@MainActor @Test(arguments:["sheet","dialog","alert","system"],["AXSecureTextField","AXProtectedContent"])
func aNameIsTypedInTheNameFieldOfASignIn(kind: String, password: String) async throws {
    let tree = DialogTree(kind:kind,title:"Sign in to Example",button:"Sign In",field:password)
    for (focus,text,runs) in [(6,"John Smith",true),(6,"John",true),(6,"John\nSmith",false),(5,"John Smith",false),(2,"John Smith",false)] {
        let posts = Posts(), desk = bridge(tree,posts,focus:focus), act = try act([["do":"type","text":text]])
        // On the sheet's own button and field the space has always been the user's.
        #expect(await desk.run(act).results == [runs ? .ok : .confirm],"\(focus) \(text.debugDescription)")
        #expect(posts.events.filter { $0.kind == .keyDown }.compactMap(\.text).joined() == (runs ? text : ""))
        if !runs { #expect(await desk.review(act,inspectMessage:true) { _,_ in true } == .invalidated(.authority)) }
    }
}

@Test func theProgramCountsOnlyFromTheSystemFolder() {
    for path in programs {
        #expect(DesktopSafety.asksForAuthority(path))
        #expect(!DesktopSafety.asksForAuthority("/Applications" + path))
    }
    #expect(!DesktopSafety.asksForAuthority("/System/Applications/Notes.app/Contents/MacOS/Notes") && !DesktopSafety.asksForAuthority(nil))
    // Nothing under the point or the keyboard can be read: the program in front counts.
    #expect(DialogTree(program:programs[0]).receiver(nil,defaultButton:true).secure)
    #expect(!DialogTree().receiver(nil,defaultButton:true).secure)
}

// Every path is recognised on every version. The files were read on macOS 27, and other versions can keep a
// program elsewhere, so only there each one has to exist as well.
@Test func theProgramsAreOnThisMac() {
    let filesKnown = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27
    #expect(!programs.isEmpty)
    for path in programs {
        #expect(DesktopSafety.asksForAuthority(path),"\(path)")
        if filesKnown { #expect(FileManager.default.fileExists(atPath:path),"\(path)") }
    }
}

@MainActor private final class Launcher {
    let posts = Posts(), executor: Executor, bridge: ToolBridge
    var opened = [String](), front = "Desk", cards = 0, composes = false
    var during: (Launcher) throws -> Void = { _ in }
    init() {
        executor = Executor(testSink:posts)
        var name = { "Desk" }, field = { false }
        bridge = ToolBridge(executor:executor,layout:{ [display] },front:{ 5 },appName:{ name() },targetAt:{ _ in nil },
                            messageField:{ _ in field() },focus:{ ("","","") },draft:{ nil })
        name = { [unowned self] in front }
        field = { [unowned self] in composes }
        bridge.record(id:"f",mapping:grid)
        executor.testLaunch = { [unowned self] app in
            #expect(posts.events.isEmpty)
            try during(self)
            opened.append(app)
            front = app
            return nil
        }
    }
}

@MainActor @Test(arguments:["wait","type","key","click","all"])
func whatFollowsOpenAppRunsInOrder(next: String) async {
    let d = Launcher()
    let after: [Command] = switch next {
    case "wait": [.wait(1)]
    case "type": [.type("Hi")]
    case "key": [.key(["cmd","n"])]
    case "click": [.click(x:33,y:44,button:.left,count:1)]
    default: [.key(["cmd","n"]),.type("Hi")]
    }
    let result = await d.bridge.run(Act(frameID:"f",commands:[.openApp("Notes")] + after))
    #expect(result.results == Array(repeating:.ok,count:after.count + 1))
    #expect(d.opened == ["Notes"] && result.front_app == "Notes")
    let down = d.posts.events.filter { $0.kind == .keyDown || $0.kind == .mouseDown }
    switch next {
    case "wait": #expect(down.isEmpty)
    case "type": #expect(down.compactMap(\.text).joined() == "Hi")
    case "key": #expect(down.last?.key == "n")
    // The picture that the act names gives the place.
    case "click": #expect(down.count == 1 && down[0].x == 33 && down[0].y == 44)
    default: #expect(down.compactMap(\.text).suffix(2) == ["H","i"] || down.compactMap(\.text).joined().hasSuffix("Hi"))
    }
}

@MainActor @Test(arguments:["fails","takeover","stop","second fails"])
func anAppThatDoesNotOpenEndsTheAct(how: String) async {
    let d = Launcher()
    d.during = { d in
        switch how {
        case "takeover": d.executor.observe(.init(kind:.mouseMove,time:1))
        case "stop": d.executor.stop("Stopped")
        case "second fails" where d.opened.isEmpty: break
        default: throw InputFailure.unavailable("Notes launch timeout: not running")
        }
    }
    let first: [Command] = how == "second fails" ? [.openApp("Mail")] : []
    let act = Act(frameID:"f",commands:first + [.openApp("Notes"),.type("Hi")])
    let result = await d.bridge.run(act)
    switch how {
    case "fails": #expect(result.results == [.failed,.skipped] && result.note?.contains("launch timeout") == true)
    case "second fails": #expect(result.results == [.ok,.failed,.skipped] && result.note?.contains("launch timeout") == true)
    default: #expect(result.results == [.interrupted,.interrupted])
    }
    #expect(d.posts.events.isEmpty)
}

// One card, one press, also with the app opened in the same act. The card names the app that gets the press.
@MainActor @Test(arguments:["external","payment","deletion"],[true,false])
func aSendAfterOpenAppKeepsItsCard(effect: String, yes: Bool) async throws {
    let d = Launcher()
    let act = try act([["do":"open_app","name":"Notes"],["do":"key","chord":"return"]],effect)
    #expect(await d.bridge.run(act).results == [.confirm,.confirm])
    #expect(d.opened.isEmpty && d.posts.events.isEmpty)
    #expect((act.review == .explicit) == (effect != "external"))
    let answer = await d.bridge.review(act,inspectMessage:true) { question,_ in
        d.cards += 1
        #expect(question.contains("Open Notes") && question.contains("in Notes") && !question.contains("Desk"),"\(question)")
        return yes
    }
    #expect(answer == (yes ? .approved : .declined))
    let result = await d.bridge.run(act,confirmed:true)
    #expect(result.results == (yes ? [.ok,.ok] : [.stale,.stale]))
    #expect(d.cards == 1 && d.posts.presses == (yes ? 1 : 0) && d.opened == (yes ? ["Notes"] : []))
}

// Whichever app open_app names, what follows runs in order without a card unless the model declares a send. A
// message field in that app opens none. Declared, the whole act waits for one card.
@MainActor @Test(arguments:["Desk","desk","Notes"],["return","line break","edit"])
func openAppOfTheAppInFrontKeepsTheCardOfItsMessageField(name: String, next: String) async throws {
    for composes in [true,false] { for effect in ["none","external"] { try await openAppInFront(name,next,composes,effect) } }
}
@MainActor private func openAppInFront(_ name: String, _ next: String, _ composes: Bool, _ effect: String) async throws {
    let d = Launcher()
    d.composes = composes
    let after: [[String:Any]] = switch next {
    case "return": [["do":"key","chord":"return"]]
    case "line break": [["do":"type","text":"Hi\n"]]
    default: [["do":"click","x":33,"y":44],["do":"type","text":"Hi"]]
    }
    let act = try act([["do":"open_app","name":name]] + after,effect), card = effect == "external"
    let result = await d.bridge.run(act)
    #expect(result.results == Array(repeating:card ? .confirm : .ok,count:after.count + 1))
    #expect(d.opened == (card ? [] : [name]) && d.posts.events.isEmpty == card)
    guard card else { return }
    #expect(await d.bridge.review(act,inspectMessage:true) { _,_ in d.cards += 1; return true } == .approved)
    #expect(await d.bridge.run(act,confirmed:true).results == Array(repeating:.ok,count:after.count + 1))
    #expect(d.cards == 1 && d.opened == [name] && !d.posts.events.isEmpty)
}

// A sign-in dialog of the app in front has no say about text that goes to the app opened first. If that app
// shows one of its own, the typed space still stops there.
@MainActor @Test(arguments:["type","type and return"],[false,true])
func textAfterOpenAppIsNotJudgedByTheDialogLeftBehind(next: String, waiting: Bool) async throws {
    let posts = Posts(), tree = DialogTree(kind:"dialog",title:"Sign in to Example",button:"Sign In",field:"AXSecureTextField")
    let desk = bridge(tree,posts), read = desk.readActivation
    var left = false
    desk.readActivation = { left && !waiting ? .init() : read($0,$1) }
    desk.executor.testLaunch = { _ in left = true; return nil }
    let send = next == "type" ? [] : [["do":"key","chord":"return"]]
    let act = try act([["do":"open_app","name":"Notes"],["do":"type","text":"See you"]] + send,"external")
    #expect(await desk.review(act,inspectMessage:true) { _,_ in true } == .approved)
    let result = await desk.run(act,confirmed:true)
    let typed = posts.events.filter { $0.kind == .keyDown }.compactMap(\.text).joined()
    if waiting { #expect(result.results.prefix(2) == [.ok,.failed] && typed == "See") }
    else { #expect(result.results.allSatisfy { $0 == .ok } && typed.hasPrefix("See you")) }
}

// macOS security in the app in front stays the user's, also when the act opens that same app first. What follows
// the opening of another app goes to that app.
@MainActor @Test(arguments:["Desk","desk","Notes"],["return","space","click","line break"])
func openAppOfTheAppInFrontKeepsItsSecurity(name: String, next: String) async throws {
    let command: [String:Any] = switch next {
    case "click": ["do":"click","x":20,"y":20]
    case "line break": ["do":"type","text":"Hi\n"]
    default: ["do":"key","chord":next]
    }
    for secure in [true,false] {
        let posts = Posts(), tree = DialogTree(kind:secure ? "system" : "sheet",title:"Share",button:"Allow")
        let desk = bridge(tree,posts), read = desk.readActivation
        var opened = [String]()
        desk.readActivation = { opened.contains("Notes") ? .init() : read($0,$1) }
        desk.executor.testLaunch = { opened.append($0); return nil }
        let act = try act([["do":"open_app","name":name],command]), held = secure && name != "Notes"
        #expect(await desk.run(act).results == (held ? [.confirm,.confirm] : [.ok,.ok]))
        #expect(opened == (held ? [] : [name]) && posts.events.isEmpty == held)
        guard held else { continue }
        #expect(await desk.review(act,inspectMessage:true) { _,_ in true } == .invalidated(.authority))
        #expect(await desk.run(act,confirmed:true).results == [.stale,.stale] && posts.events.isEmpty)
    }
}

// What the model declares decides, whichever app is in front and whatever has the keyboard: a send has its one
// card, a payment or a deletion its question. An act declared local runs, in a message field too.
@MainActor @Test(arguments:["external","payment","deletion","none"],["Desk","Notes"])
func aDeclaredEffectCountsAlsoWhenItsAppIsInFront(effect: String, name: String) async throws {
    for composes in [true,false] {
        for (command,events) in [(["do":"key","chord":"return"],1),(["do":"click","x":33,"y":44],1)] as [([String:Any],Int)] {
            let d = Launcher()
            d.composes = composes
            let act = try act([["do":"open_app","name":name],command],effect)
            let card = effect != "none"
            #expect((act.review == .explicit) == ["payment","deletion"].contains(effect))
            let first = await d.bridge.run(act)
            #expect(first.results == (card ? [.confirm,.confirm] : [.ok,.ok]),"\(composes) \(command)")
            #expect(d.posts.presses == (card ? 0 : events) && d.opened == (card ? [] : [name]))
            guard card else { continue }
            #expect(await d.bridge.review(act,inspectMessage:true) { _,_ in d.cards += 1; return true } == .approved)
            #expect(await d.bridge.run(act,confirmed:true).results == [.ok,.ok],"\(composes) \(command)")
            #expect(d.cards == 1 && d.posts.presses == events && d.opened == [name])
        }
    }
}
