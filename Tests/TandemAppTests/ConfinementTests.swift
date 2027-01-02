#if DEBUG
import AppKit
import ClockSupport
import Testing
@testable import TandemInput
@testable import TandemCapture
@testable import TandemCore
import TandemLive
@testable import TandemSession
@testable import TandemApp

// Everything here is offline. The machine is a stand-in, and the real poster hands its
// finished events to a list. Nothing reaches the window server.

private let files: pid_t = 501, mail: pid_t = 502, invoices: pid_t = 503, outside: pid_t = 900
private let good = String(repeating:"a",count:64)
private func program(_ name: String) -> String { "/tmp/\(name).app/Contents/MacOS/\(name)" }

@MainActor private final class Bench: Confinement.Machine {
    var live: [pid_t:Confinement.Running] = [:]
    var titles: [pid_t:String] = [files:"Finch Files",mail:"Finch Mail",invoices:"Finch Invoices",outside:"Safari"]
    var digests: [String:String] = [:]
    var frontPID: pid_t? = mail, keyboardPID: pid_t? = mail, keyWindow: UInt32? = 21
    // The practice apps run at level 23, above the operator's covers at 22.
    var windows = [Confinement.Surface(number:91,pid:0,layer:24),.init(number:11,pid:files,layer:23),.init(number:12,pid:files,layer:23),
                   .init(number:21,pid:mail,layer:23),.init(number:31,pid:invoices,layer:23),.init(number:90,pid:outside,layer:22)]
    var helpers: [pid_t:pid_t] = [:]
    // The mail window fills the display unless a test puts something over it.
    var over: (CGRect,Confinement.Hit)?
    var cursor = CGPoint(x:25,y:25)
    var pins = [Confinement.Pin(pid:files,started:1_000,bundleID:"local.tandem.mock.files",executable:program("FinchFiles"),sha256:good,windows:[11,12]),
                .init(pid:mail,started:2_000,bundleID:"local.tandem.mock.mail",executable:program("FinchMail"),sha256:good,windows:[21]),
                .init(pid:invoices,started:3_000,bundleID:"local.tandem.mock.invoices",executable:program("FinchInvoices"),sha256:good,windows:[31])]
    init() {
        for pin in pins {
            live[pin.pid] = .init(started:pin.started,bundleID:pin.bundleID,executable:pin.executable,
                                  stamp:.init(file:UInt64(pin.pid),size:9,modified:500,changed:500))
            digests[pin.executable] = good
        }
    }
    func running(_ pid: pid_t) -> Confinement.Running? { live[pid] }
    func digest(_ path: String) -> String? { digests[path] }
    func name(_ pid: pid_t) -> String? { titles[pid] }
    func front() -> pid_t? { frontPID }
    func keyboard() -> Confinement.Focus? { keyboardPID.map { .init(pid:$0,window:keyWindow) } }
    func hit(_ point: CGPoint) -> Confinement.Hit? {
        if let over, over.0.contains(point) { return over.1 }
        return .init(window:21,windowPID:mail,elementPID:mail,role:"AXButton")
    }
    func pointer() -> CGPoint { cursor }
    func onScreen() -> [Confinement.Surface] { windows }
    func isWebHelper(_ pid: pid_t, of owner: pid_t) -> Bool { helpers[pid] == owner }
    func bring(_ pid: pid_t) { frontPID = pid; keyboardPID = pid; keyWindow = pins.first { $0.pid == pid }?.windows[0] }
}

private let display = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
private let grid = Mapping(shotW:100,shotH:100,display:display)

@MainActor private final class Rig {
    let bench = Bench()
    var events = [CGEvent]()
    var onEvent: ((CGEvent) -> Void)?
    private(set) var executor: TandemInput.Executor!
    let poster: CGEventPoster
    private(set) var confinement: Confinement?
    init(confined: Bool = true, webHelpers: Bool = false) throws {
        if webHelpers {
            let pin = bench.pins[1]
            bench.pins[1] = .init(pid:pin.pid,started:pin.started,bundleID:pin.bundleID,executable:pin.executable,
                                  sha256:pin.sha256,windows:pin.windows,webHelpers:true)
        }
        final class Box { var rig: Rig? }
        let box = Box()
        poster = CGEventPoster(sink:{ event in box.rig?.events.append(event); box.rig?.onEvent?(event) })
        executor = TandemInput.Executor(testSink:poster)
        box.rig = self
        if confined {
            let limits = try Confinement(bench.pins,machine:bench)
            confinement = limits
            executor.confine(limits)
        }
    }
    var kinds: [CGEventType] { events.map(\.type) }
    var text: String {
        events.filter { $0.type == .keyDown }.map { event in
            var units = [UniChar](repeating:0,count:20), count = 0
            event.keyboardGetUnicodeString(maxStringLength:20,actualStringLength:&count,unicodeString:&units)
            return String(utf16CodeUnits:units,count:count)
        }.joined()
    }
    func run(_ command: Command) async throws {
        try await executor.execute(command,mapping:grid,ticket:executor.generation)
    }
    // The refusal, or nil when the command ran.
    func refusal(_ command: Command) async -> Confinement.Refusal? {
        do { try await run(command); return nil } catch { return error as? Confinement.Refusal ?? .configuration("other: \(error)") }
    }
}

private let press = Command.click(x:25,y:25,button:.left,count:1)

// The control for every refusal: the ordinary product, same command, same offline list of events.
// It posts, so an empty list in the confined run comes from the confinement.
@MainActor private func unconfined(_ command: Command) async throws -> [CGEventType] {
    let rig = try Rig(confined:false)
    try await rig.run(command)
    return rig.kinds
}

@MainActor @Test(arguments:["front","keyboard","covered","element","menuBar","closeButton","laterWindow"])
func confinedInputPassesOnlyThroughPracticeWindows(_ route: String) async throws {
    let rig = try Rig(), bench = rig.bench
    let command: Command = ["front","keyboard","laterWindow"].contains(route) ? .type("a") : press
    let whole = CGRect(x:0,y:0,width:100,height:100)
    switch route {
    case "front": bench.bring(outside)
    case "keyboard": bench.keyboardPID = outside      // Spotlight over a practice app.
    case "covered": bench.over = (whole,.init(window:90,windowPID:outside,elementPID:outside,role:"AXButton"))
    case "element": bench.over = (whole,.init(window:21,windowPID:mail,elementPID:outside))
    case "menuBar": bench.over = (whole,.init(window:91,windowPID:0,elementPID:mail,role:"AXMenuBarItem"))
    case "closeButton": bench.over = (whole,.init(window:21,windowPID:mail,elementPID:mail,role:"AXButton",subrole:"AXCloseButton"))
    default: bench.windows.append(.init(number:22,pid:mail,layer:101))   // A menu.
    }
    let refused = try #require(await rig.refusal(command))
    #expect(rig.events.isEmpty && rig.executor.postedCount == 0 && rig.executor.heldCount == 0)
    #expect(!refused.description.isEmpty)
    #expect(refused.passes == (route != "closeButton"))
    #expect(try await unconfined(command).count == (command == press ? 3 : 2))
    // The same command works once the cause has gone. Nothing latched and nothing was replayed.
    bench.bring(mail)
    bench.over = nil
    bench.windows.removeAll { $0.number == 22 }
    #expect(await rig.refusal(command) == nil)
    #expect(rig.kinds == (command == press ? [.mouseMoved,.leftMouseDown,.leftMouseUp] : [.keyDown,.keyUp]))
    #expect(rig.executor.stopReason == nil)
}

@MainActor @Test(arguments:["reused","exited","otherBundle","otherPath","otherFile","touched","idle"])
func confinedProcessIdentityIsPermanent(_ change: String) async throws {
    let rig = try Rig(), bench = rig.bench
    let original = try #require(bench.live[files])      // Not the app that receives the input.
    switch change {
    case "reused": bench.live[files]?.started += 1
    case "exited": bench.live[files] = nil
    case "otherBundle": bench.live[files]?.bundleID = "local.tandem.mock.other"
    case "otherPath": bench.live[files]?.executable = program("Other")
    case "otherFile":
        bench.live[files]?.stamp.modified = 9_000
        bench.digests[original.executable] = String(repeating:"b",count:64)
    case "touched": bench.live[files]?.stamp.changed = 9_000   // Same content, new metadata.
    default: break
    }
    let fine = change == "touched" || change == "idle"
    for command in [Command.type("a"),press,.key(["return"]),.scroll(x:20,y:20,dx:0,dy:80)] {
        let refused = await rig.refusal(command)
        #expect((refused == nil) == fine)
        #expect(try await !unconfined(command).isEmpty)
        if !fine { if case .stale = refused {} else { Issue.record("\(command): \(String(describing:refused))") } }
    }
    #expect(rig.events.isEmpty == !fine)
    // Putting everything back does not reopen a list that was once wrong.
    bench.live[files] = original
    bench.digests[original.executable] = good
    #expect((await rig.refusal(.type("a")) == nil) == fine)
}

@MainActor @Test(arguments:["click","text","chord"],["exit","switch","nothing"])
func confinedReleaseAlwaysEndsAPostedPress(_ kind: String, _ change: String) async throws {
    let rig = try Rig(), bench = rig.bench
    let command: Command = kind == "click" ? .click(x:25,y:25,button:.left,count:2) : kind == "text" ? .type("éb") : .key(["cmd","a"])
    rig.onEvent = { [unowned rig] event in
        // The first press has just gone out. The app ends or another comes forward before its release.
        guard [.leftMouseDown,.keyDown,.flagsChanged].contains(event.type), rig.events.filter({ $0.type == event.type }).count == 1 else { return }
        if change == "exit" { bench.live[mail] = nil }
        if change == "switch" { bench.bring(outside) }
    }
    let refused = await rig.refusal(command)
    #expect(rig.executor.heldCount == 0)
    let last = try #require(rig.events.last)
    #expect(last.flags.isDisjoint(with:[.maskCommand,.maskShift,.maskControl,.maskAlternate]))
    if change == "nothing" {
        #expect(refused == nil)
        #expect(rig.events.count == (kind == "click" ? 5 : 4))
        if kind == "text" { #expect(rig.text == "éb") }
        return
    }
    #expect(refused != nil)
    #expect(try await unconfined(command).count == (kind == "click" ? 5 : 4))    // The rest still goes out.
    #expect(rig.executor.stopReason == nil)     // No "Release failed".
    switch kind {
    case "click": #expect(rig.kinds == [.mouseMoved,.leftMouseDown,.leftMouseUp])
    case "text":
        #expect(rig.kinds == [.keyDown,.keyUp] && rig.text == "é")
        var units = [UniChar](repeating:0,count:20), count = 0
        last.keyboardGetUnicodeString(maxStringLength:20,actualStringLength:&count,unicodeString:&units)
        #expect(units.prefix(count).allSatisfy { $0 == 0 })     // The release carries no text to the other app.
    default:
        #expect(rig.events.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [55,55])
    }
    // A second release for the same press has nothing to end and is refused.
    let up = kind == "click" ? OSEvent(.mouseUp,x:25,y:25) : OSEvent(.keyUp,key:kind == "text" ? "unicode" : "cmd",text:kind == "text" ? "é" : nil)
    #expect(throws:Confinement.Refusal.self) { try rig.poster.post(up) }
    if change == "switch" {
        rig.onEvent = nil
        bench.bring(mail)
        #expect(await rig.refusal(command) == nil)
    }
}

// The practice apps are all allowed, so a release must also stay with the window that got its press.
@MainActor @Test(arguments:["text","key","return","chord"],["app","focus","window","unreadable","back","stay"])
func confinedReleaseStaysWithItsWindow(_ kind: String, _ change: String) async throws {
    let rig = try Rig(), bench = rig.bench
    bench.bring(files)
    let command: Command = kind == "text" ? .type("é") : .key(kind == "key" ? ["a"] : kind == "return" ? ["return"] : ["cmd","a"])
    let last = kind == "chord" ? 2 : 1      // Wait for the inner key of a shortcut.
    rig.onEvent = { [unowned rig] _ in
        guard rig.events.count == last else { return }
        switch change {
        case "app": bench.bring(mail)
        case "focus": bench.keyboardPID = mail; bench.keyWindow = 21     // Files is still the front app.
        case "window": bench.keyWindow = 12                              // Finch Calendar, the same process.
        case "unreadable": bench.keyWindow = nil
        case "back": bench.bring(mail); bench.bring(files)
        default: break
        }
    }
    #expect(await rig.refusal(command) == nil && rig.executor.heldCount == 0 && rig.executor.stopReason == nil)
    #expect(rig.events.count == last * 2)             // One release per press.
    let planned = change == "back" || change == "stay"
    for (n,event) in rig.events.dropFirst(last).enumerated() {
        #expect(event.type == (n == 0 ? .keyUp : .flagsChanged))
        var units = [UniChar](repeating:7,count:20), count = 0
        event.keyboardGetUnicodeString(maxStringLength:20,actualStringLength:&count,unicodeString:&units)
        let text = units.prefix(count).filter { $0 != 0 }
        if !planned { #expect((n > 0 || text.isEmpty) && event.flags.isEmpty) }
        else if n == 0 { #expect(!text.isEmpty && event.flags.contains(.maskCommand) == (kind == "chord")) }
    }
}

// A shortcut that lost its window halfway sends no further key, only its release.
@MainActor @Test(arguments:["app","unreadable"]) func confinedShortcutDoesNotContinueInAnotherWindow(_ change: String) async throws {
    let rig = try Rig(), bench = rig.bench
    rig.onEvent = { [unowned rig] _ in
        guard rig.events.count == 1 else { return }
        if change == "app" { bench.bring(files) } else { bench.keyWindow = nil }
    }
    #expect(await rig.refusal(.key(["cmd","a"])) != nil)
    #expect(rig.kinds == [.flagsChanged,.flagsChanged] && rig.events[1].flags.isEmpty && rig.executor.heldCount == 0)
}

@MainActor @Test(arguments:["stay","covered"]) func confinedClickReleaseEndsOnce(_ route: String) async throws {
    let rig = try Rig(), bench = rig.bench
    rig.onEvent = { [unowned rig] _ in
        guard route == "covered", rig.events.count == 2 else { return }
        bench.over = (CGRect(x:0,y:0,width:100,height:100),.init(window:11,windowPID:files,elementPID:files))
    }
    #expect(await rig.refusal(press) == nil)
    #expect(rig.kinds == [.mouseMoved,.leftMouseDown,.leftMouseUp] && rig.events[2].flags.isEmpty && rig.executor.heldCount == 0)
}

@MainActor @Test func confinedFrontChangeStopsTheNextKeystroke() async throws {
    let rig = try Rig(), bench = rig.bench
    rig.onEvent = { [unowned rig] event in if event.type == .keyUp, rig.events.count == 4 { bench.bring(outside) } }
    let refused = try #require(await rig.refusal(.type("abcd")))
    #expect(rig.text == "ab" && rig.executor.postedCharacters == 2 && refused.passes)
    #expect(refused.description.contains("No further input"))
    #expect(try await unconfined(.type("abcd")).count == 8)
    rig.onEvent = nil
    bench.bring(files)
    #expect(await rig.refusal(.type("cd")) == nil)
    #expect(rig.text == "abcd")
}

@MainActor @Test(arguments:["move","scroll","pointer","drag"])
func confinedPointerNeverLeavesPracticeWindows(_ route: String) async throws {
    let rig = try Rig(), bench = rig.bench
    let scroll = Command.scroll(x:80,y:80,dx:0,dy:80)
    #expect(try await unconfined(scroll) == [.mouseMoved,.scrollWheel])
    let corner = CGRect(x:70,y:70,width:30,height:30), foreign = Confinement.Hit(window:90,windowPID:outside,elementPID:outside)
    switch route {
    case "move":
        bench.over = (corner,foreign)
        #expect(throws:Confinement.Refusal.self) { try rig.poster.post(OSEvent(.mouseMove,x:80,y:80)) }
        #expect(rig.events.isEmpty)
        try rig.poster.post(OSEvent(.mouseMove,x:20,y:20))
        #expect(rig.kinds == [.mouseMoved])
    case "scroll":
        bench.over = (corner,foreign)
        #expect(await rig.refusal(scroll) != nil)
        #expect(rig.events.isEmpty)
        #expect(await rig.refusal(.scroll(x:20,y:20,dx:0,dy:80)) == nil)
        #expect(rig.kinds == [.mouseMoved,.scrollWheel])
    case "pointer":     // The event names a practice window but the real pointer is elsewhere.
        bench.over = (corner,foreign)
        bench.cursor = CGPoint(x:80,y:80)
        #expect(await rig.refusal(.scroll(x:20,y:20,dx:0,dy:80)) != nil)
        #expect(!rig.kinds.contains(.scrollWheel))
    default:
        try rig.poster.post(OSEvent(.mouseDown,x:20,y:20))
        #expect(throws:Confinement.Refusal.self) { try rig.poster.post(OSEvent(.mouseMove,x:30,y:30)) }
        #expect(throws:Confinement.Refusal.self) { try rig.poster.post(OSEvent(.mouseUp,x:30,y:30)) }
        try rig.poster.post(OSEvent(.mouseUp,x:20,y:20))
        #expect(rig.kinds == [.leftMouseDown,.leftMouseUp])
    }
}

// Copy, cut and paste use the owner's clipboard, which may hold the key they just pasted.
private let refusedChords = ["cmd+c","cmd+x","cmd+v","rightcmd+c","rightcmd+v","cmd+tab","cmd+space","cmd+`","cmd+q","cmd+w","cmd+h","cmd+m","cmd+n","cmd+t","cmd+l","cmd+o","cmd+,",
    "cmd+return","cmd+delete","cmd+escape","cmd+option+escape","cmd+shift+3","cmd+shift+4","cmd+shift+5","cmd+shift+z","cmd+control+q",
    "control+up","control+down","control+left","control+right","control+a","control+space","fn+a","fn+f","fn+left","option+a","shift+tab",
    "option+cmd+d","rightcontrol+up","f3","f4","f11","f12","volumeup","volumedown","mute","capslock","help","home","pageup"]
private let allowedChords = ["return","tab","escape","delete","forwarddelete","left","right","up","down","space","a","7",
    "cmd+a","cmd+z","rightcmd+a"]

@MainActor @Test(arguments:refusedChords)
func confinedShortcutsAreRefusedWhole(_ combo: String) async throws {
    let rig = try Rig(), chord = try #require(Keys.parseCombo(combo))
    let refused = try #require(await rig.refusal(.key(chord)))
    #expect(rig.events.isEmpty)       // Not even the modifier.
    #expect(try await unconfined(.key(chord)).count == chord.count * 2)
    guard case .command(let why) = refused else { Issue.record("\(refused)"); return }
    #expect(why.contains("Finch Mail"))
    // The poster refuses the last key by itself, should another caller skip the first check.
    let plan = try EventPlanner.plan(.key(chord),mapping:grid).filter { $0.kind == .keyDown }
    #expect(throws:Confinement.Refusal.self) { for event in plan { try rig.poster.post(event) } }
    #expect(rig.events.allSatisfy { $0.type == .flagsChanged })
}

@MainActor @Test(arguments:allowedChords)
func confinedScenarioKeysStillWork(_ combo: String) async throws {
    let rig = try Rig(), open = try Rig(confined:false), chord = try #require(Keys.parseCombo(combo))
    #expect(await rig.refusal(.key(chord)) == nil)
    try await open.run(.key(chord))
    // The same events, codes and modifiers as the ordinary product.
    func row(_ e: CGEvent) -> [UInt64] { [UInt64(e.type.rawValue),UInt64(e.getIntegerValueField(.keyboardEventKeycode)),e.flags.rawValue] }
    #expect(rig.events.map(row) == open.events.map(row) && rig.events.count == chord.count * 2)
}

@MainActor @Test(arguments:["\u{1B}","\u{03}","a\u{F70F}","\u{7F}","Café 中文 👩🏽‍💻, 7%"])
func confinedTextIsPlain(_ text: String) async throws {
    let rig = try Rig(), plain = text.hasPrefix("Caf")
    #expect((await rig.refusal(.type(text)) == nil) == plain)
    #expect(rig.text == (plain ? text : ""))
    #expect(try await !unconfined(.type(text)).isEmpty)
    #expect(try await unconfined(.click(x:25,y:25,button:.right,count:1)) == [.mouseMoved,.rightMouseDown,.rightMouseUp])
    #expect(await rig.refusal(.click(x:25,y:25,button:.right,count:1)) != nil)
}

// The first click on another practice window only brings its app forward. It arrives while the old one is in front.
@MainActor @Test func confinedFirstClickChangesBetweenPracticeApps() async throws {
    let rig = try Rig(), bench = rig.bench
    bench.over = (CGRect(x:0,y:0,width:100,height:100),.init(window:11,windowPID:files,elementPID:files,role:"AXButton"))
    rig.onEvent = { event in if event.type == .leftMouseDown { bench.bring(files) } }
    #expect(await rig.refusal(press) == nil && bench.frontPID == files)
    #expect(await rig.refusal(press) == nil && rig.events.count == 6)
    bench.bring(outside)                                  // From an outside app the user comes back first.
    #expect(await rig.refusal(press) != nil && rig.events.count == 6)
}

// Closing the Welcome window can leave Tandem as the front app. A click on a listed window still works
// and brings that app forward. Keys and scrolling wait until it is there.
@MainActor @Test(arguments:["click","text","key","scroll","covered","typeFirst"])
func confinedClickLeavesTandem(_ route: String) async throws {
    let rig = try Rig(), bench = rig.bench, log = Rows()
    let loop = Loop(executor:rig.executor,log:log)
    loop.confine(try #require(rig.confinement))
    bench.frontPID = getpid(); bench.keyboardPID = getpid(); bench.keyWindow = nil
    if route == "covered" { bench.over = (CGRect(x:0,y:0,width:100,height:100),.init(window:90,windowPID:outside,elementPID:outside)) }
    rig.onEvent = { event in if event.type == .leftMouseDown { bench.bring(mail) } }
    let command: Command = switch route {
    case "text", "typeFirst": .type("a")
    case "key": .key(["return"])
    case "scroll": .scroll(x:20,y:20,dx:0,dy:80)
    default: press
    }
    let act = Act(frameID:"one",commands:route == "typeFirst" ? [command,press] : [command])
    // The hit test runs at the post, so a covered click passes the first check and posts nothing.
    #expect((loop.confinedRefusal(act,approved:false) == nil) == (route == "click" || route == "covered"))
    #expect((await rig.refusal(command) == nil) == (route == "click"))
    #expect(rig.kinds.filter { $0 != .mouseMoved } == (route == "click" ? [.leftMouseDown,.leftMouseUp] : []))
    if route == "click" { #expect(await rig.refusal(.type("a")) == nil) }
}

// A page element can belong to a WebKit helper. It counts only when the list allows helpers for
// that app, macOS ties the helper to it, and the listed window is on top.
@MainActor @Test(arguments:["own","notAllowed","otherApp","otherWindow"])
func confinedWebHelpersNeedPermissionAndTheirWindow(_ route: String) async throws {
    let rig = try Rig(webHelpers:route != "notAllowed"), bench = rig.bench
    bench.helpers = [700:route == "otherApp" ? outside : mail]
    bench.keyboardPID = 700
    bench.over = (CGRect(x:0,y:0,width:100,height:100),route == "otherWindow"
        ? .init(window:90,windowPID:outside,elementPID:700) : .init(window:21,windowPID:mail,elementPID:700))
    #expect((await rig.refusal(press) == nil) == (route == "own"))
    #expect((await rig.refusal(.type("a")) == nil) == (route == "own" || route == "otherWindow"))
    #expect(rig.events.count == (route == "own" ? 5 : route == "otherWindow" ? 2 : 0))
}

@MainActor @Test(arguments:["Safari","Mail","com.apple.mail","Terminal","Finch Files","local.tandem.mock.files"])
func confinedOpenAppNeverOpens(_ name: String) async throws {
    let rig = try Rig()
    guard case .launch(let why) = await rig.refusal(.openApp(name)) else { Issue.record("Expected a refusal"); return }
    #expect(why.contains("Nothing was opened") && why.contains("click the visible window") && why.contains("Finch Invoices"))
    #expect(rig.events.isEmpty && rig.executor.openedApplication == nil)
    // The ordinary product goes on to its launcher, which tests have no workspace for.
    await #expect(throws:InputFailure.unavailable("No workspace in tests")) { try await unconfined(.openApp(name)) }
}

private final class Rows: SessionLog {
    var rows = [Object]()
    func write(_ direction: String,_ event: Object) { rows.append(event) }
    func safe(_ text: String) -> String { text }
}

// The same order as Loop's execute step. A refused open_app must not leave the bridge waiting for
// a launch that can never succeed, which would hold back every later click.
@MainActor @Test func confinedRefusalReachesTheModelAndWorkContinues() async throws {
    let rig = try Rig(), loop = Loop(executor:rig.executor,log:Rows())
    loop.confine(try #require(rig.confinement))
    let bridge = ToolBridge(executor:rig.executor,layout:{[display]},front:{ rig.bench.frontPID },appName:{"Finch"},
        targetAt:{ _ in nil },messageField:{ _ in false },focus:{ ("","","") },draft:{nil})
    func step(_ id: String, _ commands: [Command?], approved: Bool = false) async -> BatchResult {
        bridge.record(id:id,mapping:grid)
        let act = Act(frameID:id,commands:commands)
        if let refused = loop.confinedRefusal(act,approved:approved) { return refused }
        return await bridge.run(act,confirmed:approved)
    }
    for (n,approved) in [false,true].enumerated() {
        let refused = await step("open\(n)",[.openApp("Mail")],approved:approved)
        #expect(refused.results == [.failed] && refused.note?.contains("click the visible window") == true)
    }
    // Nothing of a step with a refused part goes out, whatever its position.
    let mixed = await step("mixed",[press,.key(["cmd","tab"])])
    #expect(mixed.results == [.failed,.skipped] && mixed.note?.contains("not available") == true && rig.events.isEmpty)
    #expect(await step("next",[press]).results == [.ok])
    #expect(rig.events.count == 3)
}

@MainActor private func frame(_ capture: Capture) throws -> CVPixelBuffer {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil,capture.width,capture.height,kCVPixelFormatType_32BGRA,nil,&made)
    return try #require(made)
}

@MainActor @Test(arguments:["mixed","none","stale","taken","closed","later"])
func confinedCaptureListsOnlyPracticeWindows(_ route: String) throws {
    let bench = Bench(), limits = try Confinement(bench.pins,machine:bench)
    var offered = bench.windows
    switch route {
    case "none": offered.removeAll { [files,mail,invoices].contains($0.pid) }
    case "stale": bench.live[mail] = nil
    case "taken": offered[2].pid = outside           // Mail's window number now belongs to another app.
    case "closed": offered.remove(at:1)
    case "later": offered.append(.init(number:22,pid:mail))
    default: break
    }
    if route == "mixed" || route == "later" {
        #expect(try limits.capturable(offered) == [11,12,21,31])
    } else {
        #expect(throws:Confinement.Refusal.self) { try limits.capturable(offered) }
        #expect(limits.ended != nil)
    }
}

// A practice window that is closed, minimized or on another Space ends the run. Bringing it back does not resume it.
@MainActor @Test(arguments:["shown","outsideFront","hidden","one","stale"])
func confinedFramesStopWithTheirWindows(_ route: String) async throws {
    let rig = try Rig(), bench = rig.bench
    let loop = Loop(executor:rig.executor,log:Rows())
    loop.capture.confinement = rig.confinement
    let capture = loop.capture
    let image = try frame(capture)
    capture.receive(image,time:1)
    var reads = 0
    capture.snapshot = { reads += 1; return (image,mach_absolute_time()) }
    let original = bench.windows
    switch route {
    case "outsideFront": bench.bring(outside)         // Practice windows are still on screen behind it.
    case "hidden": bench.windows.removeAll { $0.pid != outside }
    case "one": bench.windows.removeAll { $0.number == 31 }
    case "stale": bench.live[files] = nil
    default: break
    }
    if route == "shown" || route == "outsideFront" {
        _ = try capture.buffer()
        try await capture.refresh(after:mach_absolute_time())
        #expect(reads == 1)
        return
    }
    #expect(throws:Confinement.Refusal.self) { try capture.buffer() }
    #expect(throws:Confinement.Refusal.self) { try capture.jpeg() }
    await #expect(throws:Confinement.Refusal.self) { try await capture.refresh(after:mach_absolute_time()) }
    #expect(reads == 0)
    let plain = Capture()                             // The same frame without confinement still leaves.
    plain.receive(image,time:1)
    plain.snapshot = { reads += 1; return (image,mach_absolute_time()) }
    _ = try plain.buffer()
    try await plain.refresh(after:mach_absolute_time())
    #expect(reads == 1)
    bench.windows = original
    bench.live[files] = .init(started:1_000,bundleID:"local.tandem.mock.files",executable:program("FinchFiles"),
                              stamp:.init(file:501,size:9,modified:500,changed:500))
    capture.receive(image,time:mach_absolute_time())
    #expect(throws:Confinement.Refusal.self) { try capture.buffer() }
}

// The gate alone: an outside app in front stops the act before anything is read or posted there.
// In a rehearsal the watch also ends the process.
@MainActor @Test func confinedActIsHeldWhileAnotherAppIsInFront() async throws {
    let rig = try Rig(), bench = rig.bench, log = Rows()
    let loop = Loop(executor:rig.executor,log:log)
    var stopped = false
    loop.onStop = { _ in stopped = true }
    loop.confine(try #require(rig.confinement))
    #expect(log.rows.contains { $0["type"] as? String == Confinement.marker && $0["confined"] as? Bool == true })
    let act = Act(frameID:"one",commands:[press,.type("a")])
    #expect(loop.confinedRefusal(act,approved:false) == nil)
    bench.bring(outside)
    let refused = try #require(loop.confinedRefusal(act,approved:false))
    #expect(refused.results == [.failed,.skipped] && refused.note?.contains("in front") == true)
    #expect(loop.confinedRefusal(act,approved:true) == nil)   // The product's own approval path decides.
    #expect(await rig.refusal(press) != nil)
    bench.bring(mail)
    #expect(loop.confinedRefusal(act,approved:false) == nil)
    #expect(await rig.refusal(press) == nil)
    #expect(rig.events.count == 3 && !stopped && rig.executor.stopReason == nil)
}

private func list(_ edit: (inout [[String:Any]]) -> Void = { _ in }) throws -> Data {
    var rows: [[String:Any]] = [("files",files,"FinchFiles",[11,12],0,1_000),("mail",mail,"FinchMail",[21],0,2_000),("invoices",invoices,"FinchInvoices",[31],0,3_000)].map {
        ["pid":Int($0.1),"start_time":Double($0.5) / 1e6,"bundle_id":"local.tandem.mock." + $0.0,"executable":program($0.2),"sha256":good,"windows":$0.3]
    }
    edit(&rows)
    return try JSONSerialization.data(withJSONObject:["processes":rows])
}

@MainActor @Test func confinedListIsReadExactly() throws {
    let bench = Bench()
    #expect(try Confinement.read(list(),machine:bench).pins == bench.pins)
    // One process and exact whole parts, as identities.py prints them.
    let one = try list { rows in
        rows = [rows[1]]
        rows[0]["start_time"] = 7.5
        rows[0]["start_sec"] = 0; rows[0]["start_usec"] = 2_000
    }
    #expect(throws:Confinement.Refusal.self) { try Confinement.read(one,machine:bench) }   // Zero seconds is not a start.
    bench.live[mail]?.started = 1_767_151_234_123_456
    let exact = try list { rows in
        rows = [rows[1]]
        rows[0]["start_sec"] = 1_767_151_234; rows[0]["start_usec"] = 123_456
        rows[0]["windows"] = [["number":21,"title":"Finch Mail"]]
    }
    #expect(try Confinement.read(exact,machine:bench).pins.map(\.windows) == [[21]])
    for value: Any in [1_767_151_234.123456,"1767151234.123456"] {
        #expect(throws:Never.self) { try Confinement.read(list { $0 = [$0[1]]; $0[0]["start_time"] = value },machine:bench) }
    }
    #expect(throws:Confinement.Refusal.self) {
        try Confinement.read(list { $0 = [$0[1]]; $0[0]["start_time"] = "1767151234.123457" },machine:bench)
    }
    let web = try Confinement.read(list { $0 = [$0[0],$0[2]]; $0[1]["web_helpers"] = true },machine:bench)
    #expect(web.pins.map(\.webHelpers) == [false,true])
}

@MainActor @Test(arguments:["empty","text","none","six","twice","pid","start","bundle","installed","path","hash","shortHash","windows","noWindows","missing","unlisted","otherWindow","rebuilt","self"])
func confinedListFailsClosed(_ fault: String) throws {
    let bench = Bench()
    var data = try list { rows in
        switch fault {
        case "none": rows = []
        case "six": rows = (0..<6).map { n in rows[0].merging(["pid":600 + n,"bundle_id":"local.tandem.mock.x\(n)","windows":[700 + n]]) { $1 } }
        case "twice": rows[1] = rows[0]
        case "pid": rows[0]["pid"] = 777
        case "start": rows[0]["start_time"] = 1.5
        case "bundle": rows[0]["bundle_id"] = "local.tandem.mock.mail2"
        case "installed": rows[0]["bundle_id"] = "com.apple.mail"
        case "path": rows[0]["executable"] = program("Other")
        case "hash": rows[0]["sha256"] = String(repeating:"b",count:64)
        case "shortHash": rows[0]["sha256"] = "aa"
        case "windows": rows[0]["windows"] = [11,99]
        case "noWindows": rows[0]["windows"] = [Int]()
        case "missing": rows[0]["sha256"] = nil
        case "unlisted": rows[0]["windows"] = [11]
        case "otherWindow": rows[0]["windows"] = [11,12,90]
        case "self": rows[0]["pid"] = Int(getpid())
        default: break
        }
    }
    if fault == "empty" { data = Data() }
    if fault == "text" { data = Data("confine please".utf8) }
    if fault == "installed" { bench.live[files]?.bundleID = "com.apple.mail" }
    if fault == "rebuilt" { bench.live[files]?.stamp.modified = 1_001 }    // Written after the process started.
    let refused = #expect(throws:Confinement.Refusal.self) { try Confinement.read(data,machine:bench) }
    guard case .configuration = refused else { Issue.record("\(String(describing:refused))"); return }
}

@MainActor @Test func confinedLaunchArgumentCannotRunOpenByMistake() throws {
    let file = "/tmp/list.json"
    func ask(_ words: [String]) throws -> URL? { try Confinement.requested(["Tandem"] + words) }
    #expect(try ask([]) == nil)
    #expect(try ask(["--m3","review","x"]) == nil)
    for words in [["--confine"],["--confine","list.json"],["--Confine",file],["--confined",file],["--confine",file,"--m3"],
                  ["--m3","--confine",UUID().uuidString]] {
        #expect(throws:Confinement.Refusal.self) { try ask(words) }
    }
    #expect(try ask(["--confine",file])?.path == file)
}

// An input sink that cannot check each event must not run confined.
@MainActor @Test func confinedExecutorNeedsTheCheckingPoster() async throws {
    final class Other: EventPoster { var posts = 0; func post(_ event: OSEvent) { posts += 1 } }
    let bench = Bench(), other = Other(), executor = TandemInput.Executor(testSink:other)
    executor.confine(try Confinement(bench.pins,machine:bench))
    await #expect(throws:InputFailure.interrupted) { try await executor.execute(press,mapping:grid,ticket:executor.generation) }
    #expect(other.posts == 0 && executor.stopReason != nil)
    let open = TandemInput.Executor(testSink:other)
    try await open.execute(press,mapping:grid,ticket:open.generation)
    #expect(other.posts == 3)
}

@MainActor @Test func confinedMachineReadsThisProcess() throws {
    let found = try Desktop().running(getpid()), me = try #require(found)
    var info = proc_bsdinfo()
    try #require(proc_pidinfo(getpid(),PROC_PIDTBSDINFO,0,&info,Int32(MemoryLayout<proc_bsdinfo>.size)) > 0)
    #expect(me.started == Int64(info.pbi_start_tvsec) * 1_000_000 + Int64(info.pbi_start_tvusec))
    #expect(me.executable.hasPrefix("/") && me.stamp.size > 0 && me.stamp.modified <= me.started)
    #expect(try Desktop().running(99_999_999) == nil)
    #expect(!Desktop().isWebHelper(getpid(),of:getpid()))       // Not a WebKit program.
    #expect(dlsym(UnsafeMutableRawPointer(bitPattern:-2),"responsibility_get_pid_responsible_for_pid") != nil)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("abc".utf8).write(to:file)
    defer { try? FileManager.default.removeItem(at:file) }
    #expect(Desktop().digest(file.path) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
}

@MainActor private final class Card: CountdownPanel, Brain, SessionLog {
    var legacyActions = true
    let (events, stream) = AsyncStream<Data>.makeStream()
    var canShowCountdown = true
    var ticks = [Int](), summary = "", shown = 0
    func beginCountdown(_ label: String, seconds: Int, at point: CGPoint?) { summary = label }
    func countdown(_ seconds: Int) -> Bool { ticks.append(seconds); return true }
    func endCountdown() {}
    func connect(key: String) async throws {}
    func send(_ event: Object) throws {}
    func close() { stream.finish() }
    func write(_ direction: String,_ event: Object) { if event["type"] as? String == "review_shown" { shown += 1 } }
    func safe(_ text: String) -> String { text }
}

// The ordinary send: propose, five-second card, one press. Run with and without confinement
// through the same controller, session, bridge and poster, and compare everything the user sees.
@MainActor @Test(arguments:["send","switched"]) func confinedSendShowsTheSameCardAndPostsOnce(_ route: String) async throws {
    _ = NSApplication.shared
    var seen = [String]()
    for confined in [false,true] {
        let clock = ManualClock(), card = Card(), app = Controller(clock:clock), rig = try Rig(confined:confined)
        let loop = Loop(executor:rig.executor,log:card)
        if let limits = rig.confinement { loop.confine(limits) }
        loop.clock = clock
        loop.tasksEnabled = true
        app.renderOffscreen = true
        app.offscreenCountdown = card
        app.attach(loop,executor:rig.executor,voice:false)
        loop.onReady?()
        let bridge = ToolBridge(executor:rig.executor,layout:{[display]},front:{ rig.bench.frontPID },appName:{"Finch Mail"},
            targetAt:{ _ in ClickTarget(app:"Finch Mail",window:"Finch Mail",role:"AXButton",label:"Send",windowID:21) },
            messageField:{ _ in true },focus:{ ("AXTextArea","Message Robin","Finch Mail") },draft:{"Hello"})
        let brain = LiveBrain(transport:card,log:card,capture:{
            bridge.record(id:"draft",mapping:grid)
            return (Frame(id:"draft",bounds:CGRect(x:0,y:0,width:100,height:100),width:100,height:100),Data([1]),1)
        },execute:{ _,_ in BatchResult([.failed]) },confirm:{ _ in false })
        brain.clock = clock
        loop.attachTasks(brain)
        loop.attachRequests(brain)
        loop.enableTakeover(brain,bridge:bridge)
        defer { loop.stop(); brain.close(); app.detach() }
        try await loop.submit("Send Hello to Robin.")
        let args = #"{"frame_id":"draft","commands":[{"do":"click","x":25,"y":25}],"review":"routine_send","send":{"authority":"ordinary","kind":"message","recipient":"Robin","body":"Hello"}}"#
        let act = try JSONDecoder().decode(Act.self,from:Data(args.utf8))
        let first = await bridge.run(act)
        #expect(first.results == [.confirm] && rig.events.isEmpty)
        let job = Task { await loop.review(args,bridge:bridge,denyRisky:false) { await app.confirm($0) } }
        func until(_ check: () -> Bool) async throws {
            for _ in 0..<20_000 { if check() { return }; await Task.yield() }
            try #require(check())
        }
        try await until { card.shown > 0 }
        for _ in 0..<5 {
            try await until { clock.waiting(in:.seconds(1)) }
            clock.advance(.seconds(1))
        }
        let outcome = await job.value
        #expect(outcome == .approved)
        if route == "switched" { rig.bench.bring(outside) }    // After approval, before the press.
        let sent = await bridge.run(act,confirmed:true)
        let again = await bridge.run(act,confirmed:true)
        // The practice limit still keeps input out of an app that is not on its list.
        let goes = route == "send" || !confined
        #expect((sent.results == [.ok]) == goes && again.results != [.ok])
        #expect(rig.kinds == (goes ? [.mouseMoved,.leftMouseDown,.leftMouseUp] : []))
        if route == "switched" { #expect(card.shown == 1); continue }
        seen.append("\(card.summary)|\(card.ticks)|\(card.shown)|\(loop.reviewSource)|\(sent.results.map(\.status))")
    }
    guard route == "send" else { return }
    #expect(seen.count == 2 && seen[0] == seen[1])
    #expect(seen[0].contains("Robin") && seen[0].contains("[5, 4, 3, 2, 1, 0]"))
}

// A new way to post input, open something or take an image must be added to the coverage table.
@MainActor @Test func confinedRoutesAreTheKnownOnes() throws {
    let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
    let calls = [".post(tap:",".postToPid(","AXUIElementSetAttributeValue(","AXUIElementPerformAction(","openApplication(","NSWorkspace.shared.open(",
                 "SCStream(filter","SCScreenshotManager.","SCContentFilter(","CGWindowListCreateImage","CGDisplayCreateImage","NSAppleScript","Process()","CGWarpMouse"]
    var found = Set<String>()
    for module in ["TandemApp","TandemInput","TandemCapture","TandemSession","TandemCore","TandemLive","TandemMemory"] {
        let folder = root.appendingPathComponent(module)
        for name in try FileManager.default.contentsOfDirectory(atPath:folder.path) where name.hasSuffix(".swift") {
            let source = try String(contentsOf:folder.appendingPathComponent(name),encoding:.utf8)
            for call in calls where source.contains(call) { found.insert(name + " " + call) }
        }
    }
    #expect(found == ["EventPoster.swift .post(tap:","EventPoster.swift .postToPid(",
        "Launch.swift openApplication(","Launch.swift AXUIElementSetAttributeValue(","Launch.swift AXUIElementPerformAction(",
        "Capture.swift SCStream(filter","Capture.swift SCScreenshotManager.","Capture.swift SCContentFilter(",
        "Welcome.swift NSWorkspace.shared.open(","main.swift NSWorkspace.shared.open("])
}
#endif
