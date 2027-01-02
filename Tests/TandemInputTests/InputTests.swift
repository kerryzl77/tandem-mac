import ApplicationServices
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput

private let screen = DisplayGeometry(id: 1, x: -500, y: -100, widthPt: 500, heightPt: 300, scale: 2)
private let mapping = Mapping(shotW: 1000, shotH: 600, display: screen)
private let click = Command.click(x: 500, y: 300, button: .left, count: 1)
private let scroll = Command.scroll(x: 20, y: 30, dx: 0, dy: 80)

// The same commands as the model sends them, with the effect it declares.
private func declared(_ commands: [Command], frame: String, _ effect: String = "external") throws -> Act {
    let list: [[String:Any]] = commands.map { command in
        switch command {
        case .click(let x, let y, let button, let count): ["do":"click","x":x,"y":y,"button":button.rawValue,"count":count]
        case .scroll(let x, let y, let dx, let dy): ["do":"scroll","x":x,"y":y,"dx":dx,"dy":dy]
        case .type(let text): ["do":"type","text":text]
        case .key(let keys): ["do":"key","chord":keys.joined(separator:"+")]
        case .openApp(let name): ["do":"open_app","name":name]
        case .wait(let ms): ["do":"wait","ms":ms]
        }
    }
    let packet: [String:Any] = ["frame_id":frame,"effect":effect,"commands":list]
    return try JSONDecoder().decode(Act.self,from:JSONSerialization.data(withJSONObject:packet))
}

@Test func mappingRetinaAndNegativeOrigin() throws {
    let p = mapping.toGlobal(500, 300)
    #expect(p.x == -250 && p.y == 50)
    #expect(mapping.toShot(-250, 50)?.x == 500)
    #expect(mapping.toShot(-500, -100)?.y == 0)
    #expect(mapping.toShot(0, 0) == nil)
    let plan = try EventPlanner.plan(scroll, mapping: mapping)
    #expect(plan.last?.dy == -2)
    #expect(plan.first?.x == -490)
    #expect(plan.first?.y == -85)
}

@Test func chords() {
    #expect(Keys.parseCombo("Command + L") == ["cmd", "l"])
    #expect(Keys.parseCombo("cmd+shift+.") == ["cmd", "shift", "."])
    #expect(Keys.parseCombo("enter") == ["return"])
    #expect(Keys.parseCombo("cmd++") == ["cmd", "+"])
    for chord in ["", "cmd", "cmd+bad", "cmd+shift", "cmd+cmd+a", "a+b", "return+cmd"] {
        #expect(Keys.parseCombo(chord) == nil)
    }
}

@Test func keyboardLayoutLookup() {
    let table = KeyboardLayout.buildTable { code, modifiers in
        if modifiers == 0 { return [0: "q", 12: "a", 81: "="][code] }
        return code == 29 ? "=" : nil
    }
    #expect(table["a"] == KeyStroke(code: 12))
    #expect(table["q"] == KeyStroke(code: 0))
    #expect(table["="] == KeyStroke(code: 29, flags: Keys.flags(for: ["shift"])))
    #expect(table["?"] == nil)
}

@Test func unicodeChunks() throws {
    let text = "café 中文 👩🏽‍💻" + String(repeating: "a\u{301}", count: 43) + "b" + String(repeating: "\u{301}", count: 40)
    let events = try EventPlanner.plan(.type(text), mapping: mapping)
    let chunks = events.filter { $0.kind == .keyDown }.compactMap(\.text)
    #expect(chunks.joined().utf16.elementsEqual(text.utf16))
    #expect(chunks.allSatisfy { (1...20).contains($0.utf16.count) })
    #expect(events.count == chunks.count * 2)
}

@Test func takeoverAndShortcuts() {
    var arbiter = InputArbiter()
    arbiter.observe(ObservedInput(kind: .keyDown, keyCode: 53, userData: InputTag.value, time: 0))
    #expect(arbiter.generation == 0)
    for kind in [ObservedInput.Kind.keyUp, .flagsChanged, .mouseMove, .mouseDrag, .mouseDown, .mouseUp, .scroll] {
        let n = arbiter.generation
        arbiter.observe(ObservedInput(kind: kind, time: 0))
        #expect(arbiter.generation == n + 1)
    }
    arbiter.observe(ObservedInput(kind: .keyDown, keyCode: 53, time: 1))
    arbiter.observe(ObservedInput(kind: .keyDown, keyCode: 53, time: 2.01))
    #expect(!arbiter.killSwitch.stopped)
    arbiter.observe(ObservedInput(kind: .keyDown, keyCode: 53, time: 2.99))
    #expect(arbiter.killSwitch.stopped)
    var period = ObservedInput(kind: .keyDown, keyCode: 47, time: 3)
    period.flags = Keys.flags(for: ["cmd", "shift"])
    arbiter = InputArbiter()
    arbiter.observe(period)
    #expect(arbiter.killSwitch.stopped)
}

@MainActor
private final class Sink: EventPoster {
    var log: [OSEvent] = []
    var failAt: Int?
    func post(_ event: OSEvent) throws {
        if log.count == failAt {
            failAt = nil
            throw PostError.createFailed("injected")
        }
        log.append(event)
    }
}

@MainActor
private final class Rig {
    let sink = Sink()
    var front: pid_t? = 17
    var layout = [screen]
    let hold: Bool
    lazy var input = TandemInput.Executor(testSink:sink,waitForInterruption:hold)
    lazy var bridge = ToolBridge(executor: input, layout: { [unowned self] in layout },
        front: { [unowned self] in front })
    init(hold: Bool = false) { self.hold = hold; bridge.record(id: "f", mapping: mapping) }
    func run(_ commands: [Command?], _ id: String = "f") async -> [CommandResult] {
        await bridge.run(Act(frameID: id, commands: commands)).results
    }
}

@Test @MainActor func invalidBatchesRunNothing() async throws {
    let r = Rig()
    #expect(await r.run([]) == [.invalid])
    let invalid: [[Command?]] = [
        [click, .wait(1), .wait(1), scroll],
        [.openApp("Text/Edit"), .wait(0)], [click, nil], [click, .wait(5001)], [click, .wait(-1)],
        [.type("x"), .click(x: 1000, y: 0, button: .left, count: 1)],
        [.click(x: 1, y: 1, button: .left, count: 3)], [.type("x"), .scroll(x: 0, y: -1, dx: 0, dy: 1)]
    ]
    for batch in invalid {
        r.bridge.record(id: "f", mapping: mapping)
        let result = await r.run(batch)
        #expect(result == Array(repeating: .invalid, count: batch.count))
    }
    #expect(r.sink.log.isEmpty)
    // A declared send inside a batch opens one card for the whole batch.
    for commands in [#"{"do":"click","x":20,"y":20},{"do":"scroll","x":20,"y":20,"dy":10}"#,#"{"do":"click","x":20,"y":20}"#] {
        let raw = #"{"frame_id":"f","effect":"external","commands":[\#(commands)]}"#
        let act = try JSONDecoder().decode(Act.self,from:Data(raw.utf8))
        #expect(await r.bridge.run(act).results == Array(repeating:.confirm,count:act.commands.count))
    }
    #expect(r.sink.log.isEmpty)
}

@Test @MainActor func decodedBatch() async throws {
    let r = Rig()
    let raw = #"{"frame_id":"f","commands":[{"do":"scroll","x":10,"y":20,"dy":-42},{"do":"click","x":30,"y":100,"count":2},{"do":"key","chord":"enter"}]}"#
    let act = try JSONDecoder().decode(Act.self, from: Data(raw.utf8))
    #expect(await r.bridge.run(act).results == [.ok, .ok, .ok])
    #expect(r.sink.log.filter { $0.kind == .mouseDown }.map(\.clickState) == [1, 2])
    #expect(r.sink.log.last?.key == "return")
    for raw in [#"{"do":"click","x":0}"#, #"{"do":"scroll","dy":0,"y":0}"#,
                #"{"do":"click","x":"bad","y":0}"#, #"{"do":"key","chord":"broken"}"#,
                #"{"do":"drag"}"#, "42"] {
        let bad = #"{"frame_id":"f","commands":[{"do":"type","text":"never"},\#(raw)]}"#
        let event = try JSONDecoder().decode(Act.self, from: Data(bad.utf8))
        #expect(await r.bridge.run(event).results == [.invalid, .invalid])
    }
    #expect(!r.sink.log.contains { $0.text == "never" })
}

@Test @MainActor func staleAndFocus() async {
    let r = Rig()
    for i in 1...1023 { r.bridge.record(id: "f\(i)", mapping: mapping) }
    #expect(await r.run([.wait(0)]) == [.ok])
    r.bridge.record(id: "f1024", mapping: mapping)
    #expect(await r.run([click]) == [.stale])
    #expect(await r.run([click], "unknown") == [.stale])
    #expect(r.sink.log.isEmpty)
    // Another app comes to the front by itself. The input goes out once. A changed display stops it.
    r.front = 22
    #expect(await r.run([.wait(0), .type("a"), click], "f1024") == [.ok, .ok, .ok])
    #expect(r.sink.log.filter { [.keyDown,.mouseDown].contains($0.kind) }.count == 2)
    let posted = r.sink.log.count
    r.layout[0].scale = 1
    #expect(await r.run([.wait(0), .type("blocked"), click], "f1024") == [.stale, .stale, .stale])
    #expect(r.sink.log.count == posted)
}

@Test @MainActor func queuedCallsAndInterruption() async throws {
    let r = Rig(hold:true)
    let first = Task { await r.run([.wait(5000), click]) }
    defer { first.cancel() }
    // Synchronize on the real queue, even when AppKit tests occupy the main actor.
    for _ in 0..<2000 where !r.bridge.busy { await Task.yield() }
    try #require(r.bridge.busy)
    let ticket = r.input.generation
    let next = Task { await r.bridge.run(Act(frameID: "f", commands: [click]), ticket: ticket) }
    defer { next.cancel() }
    for _ in 0..<2000 where r.bridge.queuedCount == 0 { await Task.yield() }
    try #require(r.bridge.queuedCount == 1)
    r.input.observe(ObservedInput(kind: .mouseMove, time: 1))
    #expect(await first.value == [.interrupted, .interrupted])
    #expect(await next.value.results == [.interrupted])
    #expect(r.sink.log.isEmpty)
}

@Test @MainActor func heldInputReleasedOnCancelAndStop() async throws {
    for cmd in [Command.key(["cmd","shift","l"]), click, .type("中文")] {
        let r = Rig(hold:true)
        let action = Task { await r.run([cmd, .wait(0)]) }
        while r.input.heldCount == 0 && r.sink.log.count < 2 { await Task.yield() }
        if cmd == click { r.input.stop() } else { action.cancel() }
        #expect(await action.value == [.interrupted, .interrupted])
        #expect(r.input.heldCount == 0)
        #expect(r.sink.log.last?.kind == (cmd == click ? .mouseUp : .keyUp))
    }
}

@Test @MainActor func failedChordReleasesInReverse() async throws {
    let r = Rig()
    r.sink.failAt = 2
    #expect(await r.run([.key(["cmd", "shift", "l"]), click]) == [.failed, .skipped])
    #expect(r.sink.log.compactMap(\.key) == ["cmd", "shift", "shift", "cmd"])
    #expect(r.sink.log.last?.flags == 0)
    #expect(r.input.heldCount == 0)
}

@Test @MainActor func clickMarkerAndRotation() async {
    let r = Rig()
    #expect(await r.run([click]) == [.ok])
    #expect(r.bridge.lastClick == CGPoint(x: -250, y: 50))
    r.layout[0].rotation = 180
    #expect(await r.run([click]) == [.stale])
    #expect(r.bridge.lastClick == nil)
}

@Test @MainActor func userInputDuringChordReleasesAndStopsFurtherEvents() async {
    let r = Rig(hold:true)
    let task = Task { await r.run([.key(["cmd", "shift", "l"]), click]) }
    while r.sink.log.isEmpty { await Task.yield() }
    var stop = ObservedInput(kind: .keyDown, keyCode: 47, time: 10)
    stop.flags = Keys.flags(for: ["cmd", "shift"])
    r.input.observe(stop)
    #expect(await task.value == [.interrupted, .interrupted])
    #expect(r.input.heldCount == 0)
    #expect(r.sink.log.last?.kind == .keyUp)
    #expect(await r.run([click]) == [.interrupted])
    #expect(!r.sink.log.contains { $0.kind == .mouseDown })
}

@Test @MainActor func confirmedSendRechecksContext() async throws {
    let r = Rig()
    let action = try JSONDecoder().decode(Act.self,from:Data(#"{"frame_id":"f","effect":"external","commands":[{"do":"click","x":20,"y":20}]}"#.utf8))
    #expect(await r.bridge.run(action).results == [.confirm])
    r.layout[0].x += 1
    #expect(await r.bridge.run(action, confirmed: true).results == [.stale])
    #expect(r.sink.log.isEmpty)
    r.layout = [screen]
    r.front = 99
    #expect(await r.bridge.run(action, confirmed: true).results == [.ok])
    #expect(r.sink.log.filter { $0.kind == .mouseDown }.count == 1)
}

@Test @MainActor func promptInputDoesNotDisableTakeover() {
    let r = Rig()
    r.input.awaitingDecision = true
    r.input.observe(ObservedInput(kind: .keyDown, keyCode: Keys.codes["y"], time: 1))
    r.input.observe(ObservedInput(kind: .keyUp, keyCode: Keys.codes["return"], time: 2))
    #expect(r.input.generation == 0)
    r.input.observe(ObservedInput(kind: .mouseMove, time: 3))
    #expect(r.input.generation == 1)
    r.input.observe(ObservedInput(kind: .keyDown, keyCode: Keys.escapeKeyCode, time: 4))
    r.input.observe(ObservedInput(kind: .keyDown, keyCode: Keys.escapeKeyCode, time: 4.3))
    #expect(r.input.stopReason == "Esc pressed twice")
}

@Test func launchStates() {
    var s = LaunchState()
    #expect(s.next(expired: false, requested: false) == .open)
    #expect(s.next(expired: false, requested: true) == .wait)
    s.running = true
    s.hidden = true
    #expect(s.next(expired: false, requested: false) == .activate)
    s.hidden = false
    #expect(s.next(expired: false, requested: false) == .activate)
    s.front = true
    #expect(s.next(expired: false, requested: false) == .open)
    #expect(s.next(expired: false, requested: true) == .wait)
    #expect(s.description.contains("no visible window"))
    s.minimized = true
    #expect(s.next(expired: false, requested: true) == .restore)
    s.visible = true
    #expect(s.next(expired: false, requested: true) == .ready)
    s.responsive = false
    #expect(s.next(expired: false, requested: true) == .wait)
    #expect(s.next(expired: true, requested: true) == .timeout)
    #expect(s.description.contains("unresponsive"))
}

@Test @MainActor func failureAndInterruptionRequireLatestResult() async {
    for interrupted in [true, false] {
        let r = Rig()
        if interrupted {
            let ticket = r.input.generation
            r.input.observe(ObservedInput(kind: .mouseMove, time: 1))
            let batch = await r.bridge.run(Act(frameID: "f", commands: [click]), ticket: ticket)
            #expect(batch.results == [.interrupted])
        } else {
            r.sink.failAt = 0
            #expect(await r.run([.type("x")]) == [.failed])
            // A failed command holds nothing. The next one runs on the same recent picture.
            #expect(await r.run([click]) == [.ok])
            continue
        }
        // Only a picture from before the user's input is out of date.
        #expect(await r.run([click, .type("no"), .key(["a"])]) == [.stale, .stale, .stale])
        #expect(r.sink.log.isEmpty)
        r.bridge.record(id: "result", mapping: mapping)
        r.bridge.record(id: "look", mapping: mapping)
        #expect(await r.run([click], "result") == [.ok])
        #expect(await r.run([click], "look") == [.ok])
    }
}

// The launch failed. The model reads that and carries on with whatever is in front.
@Test @MainActor func failedOpenHoldsNothing() async {
    let r = Rig()
    // The injected executor has no workspace, so launching always fails.
    #expect(await r.run([.openApp("Example")]) == [.failed])
    r.bridge.record(id: "f2", mapping: mapping)
    #expect(await r.run([click], "f") == [.ok])
    #expect(await r.run([.wait(0)], "f2") == [.ok])
    #expect(await r.run([.type("x")], "f2") == [.ok])
    #expect(r.sink.log.filter { $0.kind == .keyDown }.compactMap(\.text) == ["x"])
}

@Test @MainActor func reportsCrossAppTargetWithoutBlocking() async {
    let sink = Sink()
    let target = ClickTarget(app: "Other", window: "Before click", role: "AXButton", label: "OK", windowID: 10)
    let bridge = ToolBridge(executor: TandemInput.Executor(testSink: sink), layout: { [screen] },
        front: { 11 }, appName: { "Front" }, targetAt: { _ in target })
    bridge.record(id: "f", mapping: mapping)
    let result = await bridge.run(Act(frameID: "f", commands: [click]))
    #expect(result.results == [.ok])
    #expect(result.front_app == "Front")
    #expect(result.click == target)
    let next = await bridge.run(Act(frameID: "f", commands: [.wait(0)]))
    #expect(next.click == nil)
    #expect(next.front_app == "Front")
}

@Test func printableLayersAndSingleCharacterConsumers() throws {
    for symbol in ["*", "!", "?", "^", "~"] {
        #expect(Keys.parseCombo(symbol) == [symbol])
        let plan = try EventPlanner.plan(.key([symbol]), mapping: mapping)
        #expect(plan.first?.key == symbol)
    }
    let events = try EventPlanner.plan(.type("Q*7👩🏽‍💻"), mapping: mapping)
    #expect(events.filter { $0.kind == .keyDown }.compactMap(\.text) == ["Q","*","7","👩🏽‍💻"])
}

@Test func coldLaunchAllowance() {
    #expect(LaunchState.budget(cold: true) == .seconds(48))
    #expect(LaunchState.budget(cold: false) == .seconds(10))
}

// Waits after Return run, and so does everything else: the model's order is the order.
@Test @MainActor func returnOnlyPermitsWaiting() async {
    let r = Rig()
    #expect(await r.run([.key(["return"]),.wait(0),.wait(1)]) == [.ok,.ok,.ok])
    #expect(await r.run([.key(["return"]),.wait(0),.type("x")]) == [.ok,.ok,.ok])
    #expect(r.sink.log.filter { $0.kind == .keyDown }.map { $0.text ?? $0.key ?? "" } == ["return","return","x"])
}

// Each input is posted once and in the model's order after a Return, a shortcut with Return or a line break.
@Test(arguments:["return","command","break","twice","last"]) @MainActor func whatFollowsReturnRunsOnceInOrder(route:String) async {
    let r = Rig()
    let first: Command = switch route {
    case "command": .key(["cmd","return"])
    case "break": .type("a\nb")
    case "last": click
    default: .key(["return"])
    }
    let second: Command = route == "twice" || route == "last" ? .key(["return"]) : click
    #expect(await r.run([first,second]) == [.ok,.ok])
    let steps = r.sink.log.compactMap { event -> String? in
        event.kind == .mouseDown ? "click" : event.kind == .keyDown ? event.text ?? event.key : nil
    }
    let wanted = ["return":["return","click"],"command":["return","click"],"twice":["return","return"],"last":["click","return"]][route]
    if let wanted { #expect(steps.filter { $0 != "cmd" } == wanted,"\(steps)") }
    else { #expect(steps.count == 4 && steps.first == "a" && steps[2] == "b" && steps.last == "click","\(steps)") }
    #expect(r.sink.log.filter { $0.kind == .mouseDown }.count == r.sink.log.filter { $0.kind == .mouseUp }.count)
    #expect(r.sink.log.filter { $0.kind == .keyDown }.count == r.sink.log.filter { $0.kind == .keyUp }.count)
}

// A batch with a line break runs whole. It used to come back unrun.
@Test @MainActor func multilineBatchExplainsHowToRetry() async throws {
    let r = Rig()
    let json = #"{"frame_id":"f","commands":[{"do":"type","text":"apples\nbread\nmilk"},{"do":"key","chord":"cmd+a"},{"do":"key","chord":"cmd+b"}]}"#
    let act = try JSONDecoder().decode(Act.self, from: Data(json.utf8))
    let result = await r.bridge.run(act)
    #expect(result.results == [.ok, .ok, .ok])
    #expect(result.note?.contains("same act") != true)
    let keys = r.sink.log.filter { $0.kind == .keyDown }.map { $0.text ?? $0.key ?? "" }
    #expect(keys.dropLast(4).joined() == "apples\nbread\nmilk" && keys.suffix(4) == ["cmd","a","cmd","b"],"\(keys)")
}

// The model declares a deletion. No key or shortcut is read as one.
@Test @MainActor func deletionChecksTextFocus() async {
    for key in [["delete"],["forwarddelete"],["cmd","delete"],["cmd","w"],["cmd","q"],["cmd","shift","w"]] {
        let r = Rig()
        #expect(await r.run([.key(key)]) == [.ok])
        #expect(r.sink.log.contains { $0.kind == .keyDown && $0.key == key.last })
    }
}

@Test func composerHeuristics() {
    #expect(DesktopSafety.composer(role:"AXTextArea",metadata:"Write a message…",sendNearby:false))
    #expect(DesktopSafety.composer(role:"AXTextField",metadata:"回复",sendNearby:false))
    #expect(DesktopSafety.composer(role:"AXTextField",metadata:"",sendNearby:true))
    #expect(!DesktopSafety.composer(role:"AXTextArea",metadata:"Editor",sendNearby:false))
    #expect(!DesktopSafety.composer(role:"AXButton",metadata:"Send message",sendNearby:true))
}

// A send that the model declares holds the whole batch for its card. The message field beside it changes nothing:
// the same batch without the declaration runs at once.
@Test @MainActor func messageReturnReviewsOnePressAcrossAppChanges() async throws {
    let sink = Sink(), input = TandemInput.Executor(testSink:sink)
    var focused = true, pid: pid_t = 11, screens = [screen]
    let bridge = ToolBridge(executor:input,layout:{ screens },front:{pid},appName:{"Local"},
                            messageField:{ focused || $0 != nil })
    bridge.record(id:"test",mapping:mapping)
    let act = try declared([.type("test"),.key(["return"]),.wait(1)],frame:"test")
    #expect(await bridge.run(act).results == [.confirm,.confirm,.confirm])
    focused = false
    #expect(await bridge.run(try declared([click,.key(["return"])],frame:"test")).results == [.confirm,.confirm])
    #expect(sink.log.isEmpty)
    for field in [true,false] {
        focused = field
        let plain = Sink(), direct = ToolBridge(executor:TandemInput.Executor(testSink:plain),layout:{ [screen] },front:{11},
                                                messageField:{ focused || $0 != nil })
        direct.record(id:"test",mapping:mapping)
        #expect(await direct.run(Act(frameID:"test",commands:[.type("test"),.key(["return"]),.wait(1)])).results == [.ok,.ok,.ok])
        #expect(await direct.run(try declared([click,.key(["return"])],frame:"test","none")).results == [.ok,.ok])
        #expect(plain.log.filter { $0.kind == .keyDown && $0.key == "return" }.count == 2)
    }
    // The display changes under the card: nothing goes out.
    let refused = await bridge.approve(act) { label in
        #expect(label.contains("return") && label.contains("Local"))
        screens[0].scale = 1
        return true
    }
    #expect(!refused && sink.log.isEmpty)
    // Another app comes to the front under the card: the whole batch goes out once.
    screens = [screen]
    #expect(await bridge.approve(act) { _ in pid = 20; return true })
    #expect(await bridge.run(act,confirmed:true).results == [.ok,.ok,.ok])
    let downs = sink.log.filter { $0.kind == .keyDown }.count
    #expect(downs == 5)
    #expect(await bridge.run(act,confirmed:true).results == [.stale,.stale,.stale])
    #expect(sink.log.filter { $0.kind == .keyDown }.count == downs)
}

@Test @MainActor func lateMessageFocusNeverReplaysText() async {
    let sink = Sink()
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{11},
                            messageField:{ _ in !sink.log.isEmpty })
    bridge.record(id:"test",mapping:mapping)
    bridge.insertionCheck = { text in { sink.log.contains { $0.text == text } } }
    let result = await bridge.run(Act(frameID:"test",commands:[.type("x"),.key(["return"])]))
    // A message field that shows itself only after the text: the text goes in once, and Return once.
    #expect(result.results == [.ok,.ok])
    #expect(sink.log.filter { $0.kind == .keyDown && $0.text == "x" }.count == 1)
    #expect(sink.log.filter { $0.kind == .keyDown && $0.key == "return" }.count == 1)
}

@Test @MainActor func revealBeforeConfirmChecks() async {
    let sink = Sink()
    var covered = true
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },
                            front:{11})
    bridge.record(id:"test",mapping:mapping)
    bridge.clearPointer = { point in
        #expect(point == CGPoint(x:-250,y:50))
        covered = false
        return true
    }
    // What lies under the panel is a macOS security control. It is read after the panel has moved.
    bridge.readActivation = { _,_ in .init(protected:!covered) }
    let result = await bridge.run(Act(frameID:"test",commands:[click]))
    #expect(result.results == [.confirm] && sink.log.isEmpty)
}

// Every kind of line break: declared as a send, nothing of the text goes in before the card. Undeclared, the
// text is typed whole, in a message field too.
@Test @MainActor func unicodeReturnRequiresApprovalBeforeAnyPrefix() async throws {
    let sink = Sink()
    var composer = true
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{11},
                            messageField:{ composer || $0 != nil })
    bridge.record(id:"f",mapping:mapping)
    for newline in ["\n", "\r", "\r\n", "\u{3}", "\u{2028}", "\u{2029}", "\u{85}"] {
        let commands: [Command] = [.type("a\(newline)b"),.wait(1)]
        #expect(await bridge.run(try declared(commands,frame:"f")).results == [.confirm,.confirm])
        let plain = Sink(), direct = ToolBridge(executor:TandemInput.Executor(testSink:plain),layout:{ [screen] },front:{11},
                                                messageField:{ _ in true })
        direct.record(id:"f",mapping:mapping)
        #expect(await direct.run(Act(frameID:"f",commands:commands)).results == [.ok,.ok])
        #expect(plain.log.contains { $0.kind == .keyDown && $0.text == "b" })
    }
    composer = false
    #expect(await bridge.run(try declared([click,.type("test\r")],frame:"f")).results == [.confirm,.confirm])
    #expect(sink.log.isEmpty)
    #expect(await bridge.run(Act(frameID:"f",commands:[click,.type("test\r")])).results == [.ok,.ok])
    #expect(await bridge.run(Act(frameID:"f",commands:[.type("a\nb")])).results == [.ok])
}

// Focus that moves inside a batch never holds the rest of it. The press the model asked for goes out once.
@Test @MainActor func lateFocusHoldsNoReturnAndNoSpace() async {
    for command in [Command.type("x\r"), .key(["space"])] {
        let sink = Sink()
        let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{11},
                                messageField:{ _ in !sink.log.isEmpty },
                                focus:{ sink.log.isEmpty || command != .key(["space"]) ? ("","","") : ("AXButton","Pay","Checkout") })
        bridge.record(id:"f",mapping:mapping)
        let act = Act(frameID:"f",commands:command == .key(["space"]) ? [click,command] : [command])
        #expect(await bridge.run(act).results.last == .ok)
        #expect(sink.log.filter { $0.kind == .keyDown && ($0.text == "\r" || $0.key == "space") }.count == 1)
    }
}

@Test @MainActor func approvalShowsWholeBatchTextAndDestination() async {
    let sink = Sink()
    var name = "Message"
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{11},
                            appName:{"Local"},targetAt:{ _ in
        ClickTarget(app:"Local",window:"Draft 3",role:"AXTextField",label:name,windowID:4)
    })
    bridge.record(id:"f",mapping:mapping)
    let text = " \"👋\" " + String(repeating:"a",count:160) + "\tend"
    let act = Act(frameID:"f",commands:[click,.type(text),.key(["return"])])
    let allowed = await bridge.approve(act) { question in
        for part in ["Click",String(reflecting:text),"Message","Draft 3","Local","return"] {
            #expect(question.contains(part))
        }
        name = "Different recipient"
        return true
    }
    #expect(allowed && sink.log.isEmpty)
    #expect(await bridge.run(act,confirmed:true).results == [.ok,.ok,.ok])
    #expect(await bridge.run(act,confirmed:true).results.allSatisfy { $0 == .stale })
    #expect(sink.log.filter { $0.kind == .keyDown }.compactMap(\.text).joined() == text)
}

@Test @MainActor func returnAndSpaceOnRiskyButtons() async throws {
    let sink = Sink()
    var name = "Send"
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{11},
                            appName:{"Local"},focus:{ ("AXButton",name,"Draft") })
    bridge.record(id:"f",mapping:mapping)
    for button in ["Send","Delete item","PAY"] {
        name = button
        for key in ["return","space"] {
            // Declared: the card names the button. The same key declared local runs, whatever the button is called.
            let raw = #"{"frame_id":"f","effect":"external","commands":[{"do":"key","chord":"\#(key)"}]}"#
            let act = try JSONDecoder().decode(Act.self,from:Data(raw.utf8)), before = sink.log.count
            #expect(await bridge.run(act).results == [.confirm])
            #expect(bridge.approvalTarget(act).label.contains(button))
            #expect(sink.log.count == before)
            #expect(await bridge.run(Act(frameID:"f",commands:[.key([key])])).results == [.ok])
            #expect(sink.log.count > before)
        }
    }
    name = "Expand"
    #expect(await bridge.run(Act(frameID:"f",commands:[.key(["space"])])).results == [.ok])
}

@Test @MainActor func textEditTakeoverPreservesPartialDocument() async throws {
    let r = Rig()
    var tookOver = false
    let bridge = ToolBridge(executor:r.input,layout:{ [screen] },front:{ 17 },validate:{ event in
        guard !tookOver, event.kind == .keyDown, event.text == "5" else { return }
        tookOver = true
        r.input.observe(.init(kind:.keyDown,keyCode:7,time:1))
        r.input.observe(.init(kind:.keyUp,keyCode:7,time:2))
    })
    func typed() -> String { r.sink.log.filter { $0.kind == .keyDown }.compactMap(\.text).joined() }
    let list = (1...20).map(String.init).joined(separator:"\n")
    let original = Act(frameID:"before",commands:[.type(list)])
    bridge.record(id:"before",mapping:mapping)
    let first = await bridge.run(original)
    #expect(first.results == [.interrupted])
    #expect(typed() == "1\n2\n3\n4\n")
    #expect(r.input.heldCount == 0 && r.input.stopReason == nil)
    // A new observation cannot make an old command or its approval valid.
    bridge.record(id:"after",mapping:mapping)
    #expect(await bridge.run(original,confirmed:true).results == [.stale])
    let prefix = typed()
    // Simulate a new model command for the missing suffix, preserving the owner's x.
    let suffix = (5...20).map(String.init).joined(separator:"\n")
    let fresh = Act(frameID:"after",commands:[.type("\n" + suffix)])
    #expect(await bridge.run(fresh).results == [.ok])
    let document = prefix + "x" + typed().dropFirst(prefix.count)
    #expect(document == "1\n2\n3\n4\nx\n" + suffix)
    #expect(r.input.heldCount == 0)
}

@Test @MainActor func independentClicksShareOneFrameAndRecheckEveryTarget() async {
    for scenario in ["ok","moved","send","lateSend","window","focus","display","missing","old","duplicate","mixed","approved","takeover"] {
        let sink = Sink(), app: pid_t = 17
        let input = TandemInput.Executor(testSink:sink)
        func committed() -> Bool { sink.log.contains { $0.kind == .mouseUp } }
        var moved = screen
        moved.x += 1
        let bridge = ToolBridge(executor:input,layout:{ scenario == "display" && committed() ? [moved] : [screen] },
            front:{ scenario == "focus" && committed() ? 22 : app },appName:{"Shop"},
            targetAt:{ point in
                if scenario == "missing" { return nil }
                let changed = scenario == "moved" && committed()
                return ClickTarget(app:"Shop",window:"Stock",role:"AXButton",
                                   label:changed ? "Next" : scenario == "send" || (scenario == "lateSend" && committed()) ? "Send" : "+",windowID:scenario == "window" && point.x > -250 ? 2 : 1)
            },validate:{ event in
                if scenario == "takeover" && committed() { input.cancelBatch() }
            })
        bridge.record(id:"f",mapping:mapping)
        if scenario == "old" { bridge.record(id:"new",mapping:mapping) }
        let second = Command.click(x:540,y:300,button:.left,count:1)
        let third = Command.click(x:580,y:300,button:.left,count:1)
        let act = Act(frameID:"f",commands:[click,scenario == "duplicate" ? click : second,scenario == "mixed" ? .type("x") : third])
        let result = await bridge.run(act,confirmed:scenario == "approved")
        let downs = sink.log.filter { $0.kind == .mouseDown }.count
        switch scenario {
        // What is under a point, whether it can be read and which app is in front hold nothing.
        case "ok","moved","window","focus","missing","old","duplicate","lateSend":
            #expect(result.results == [.ok,.ok,.ok] && downs == 3)
        // Buttons that are called Send when the act arrives: one card for the act, and nothing before it (SPEC 1.12).
        case "send": #expect(result.results == [.confirm,.confirm,.confirm] && downs == 0)
        case "mixed": #expect(result.results == [.ok,.ok,.ok] && downs == 2)
        // One card, one press. What follows it did not run.
        case "approved": #expect(result.results.count == 3 && result.results.first == .ok && !result.results.dropFirst().contains(.ok) && downs == 1,"\(result.results)")
        // The display changed after the first click.
        case "display": #expect(result.results == [.ok,.stale,.stale] && downs == 1)
        case "takeover": #expect(downs == 1 && result.results.last == .interrupted)
        default: #expect(downs == 0 && !result.results.contains(.ok))
        }
    }
}

@Test func sendReviewChecksTheFullGroupEvenOnCrowdedWindows() {
    func eligible(_ last: String, label: String = "") -> Bool {
        DesktopSafety.unambiguous(Array(0...127), field:1, button:2,
            role:{ $0 == 127 ? last : "AXStaticText" }, label:{ _ in label })
    }
    #expect(eligible("AXStaticText"))
    #expect(eligible("AXButton",label:"Add"))
    #expect(!eligible("AXTextField"))
    #expect(!eligible("AXButton",label:"Send message"))
    #expect(!eligible(""))
}

@Test @MainActor func launchResultIdentifiesTheActualHostOnlyWhileItIsInFront() {
    func note(_ front: pid_t?, _ display: String = "ChatGPT") -> String? {
        ToolBridge.launchNote(requested:"Codex",displayName:display,bundleID:"com.openai.codex",
                              opened:42,front:front)
    }
    #expect(note(42) == #"Opened "Codex". The same app is in front as "ChatGPT" (com.openai.codex)."#)
    #expect(note(42,"codex") == nil)
    #expect(note(43) == nil)
    #expect(note(nil) == nil)
}

@Test @MainActor func expandedPanelCannotInvalidateUnchangedSend() async {
    let sink = Sink()
    var covered = false
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{11},
        targetAt:{ _ in ClickTarget(app:covered ? "Panel" : "Mail",window:"Draft",role:"AXButton",
            label:covered ? "Close" : "Send",windowID:covered ? 9 : 4) })
    bridge.record(id:"f",mapping:mapping)
    bridge.clearPointer = { _ in defer { covered = false }; return covered }
    let act = Act(frameID:"f",commands:[click])
    var prompts = 0
    let decision = await bridge.approve(act) { _ in
        prompts += 1
        covered = true
        return true
    }
    #expect(decision && !covered && prompts == 1 && sink.log.isEmpty)
}

@Test func sendButtonMayHaveAnAccessibilityWrapper() {
    // AppKit's accessibilityChildren lists the button cell. Hit testing
    // returns its AXButton and reports the editor group as its parent.
    func eligible(_ controls:[Int]) -> Bool {
        let roles = [1:"AXTextArea",2:"AXUnknown",3:"AXButton",4:"AXTextField",5:"AXButton"]
        let visible = DesktopSafety.composerControls([1,2],role:{ roles[$0]! },children:{ $0 == 2 ? controls : [] })
        return DesktopSafety.unambiguous(visible,field:1,button:3,role:{roles[$0]!},label:{_ in "Send"})
    }
    #expect(eligible([3]))
    #expect(!eligible([]))
    #expect(!eligible([3,4]))
    #expect(!eligible([3,5]))
}

@Test func formButtonsThatPublishMessagesRequireReview() {
    for label in ["Post", "Publish now", "Reply", "Comment", "Queue", "Steer", "发送", "发布", "评论", "回复"] {
        #expect(DesktopSafety.sendLikeLabel(label))
    }
    #expect(!DesktopSafety.sendLikeLabel("Record"))
}

@Test @MainActor func editThenFocusNextFieldInOneFrame() async throws {
    let scenarios = ["ok","wrongFocus","moved","wrongValue","send","lateSend","uncertain"]
    for button in [false,true] {
        for scenario in scenarios + (button ? ["composer","lateEdit","submit","steer"] : []) {
            try await checkFormEdit(button:button, scenario:scenario)
        }
    }
}

@MainActor private func checkFormEdit(button:Bool, scenario:String) async throws {
    let sink = Sink()
    let input = TandemInput.Executor(testSink:sink)
    func second(_ point:CGPoint) -> Bool { point.x > -250 }
    let bridge = ToolBridge(executor:input,layout:{[screen]},front:{17},appName:{"Form"},
        targetAt:{ point in
            let changed = scenario == "moved" && sink.log.contains { $0.kind == .keyDown }
            let label = ["submit":"Submit","steer":"Steer","send":"Send","lateSend":sink.log.contains { $0.kind == .keyDown } ? "Send" : "Pickup"][scenario] ?? "Pickup"
            return ClickTarget(app:"Form",window:"Plan",
                role:button && second(point) ? "AXButton" : "AXTextField",
                label:second(point) ? (changed ? "New" : label) : "Tray",windowID:1)
        },messageField:{ _ in scenario == "composer" },focus:{ ("AXTextField",scenario == "wrongFocus" ? "Other" : "Tray","Plan") })
    var reads = 0
    if scenario != "uncertain" {
        bridge.insertionCheck = { text in {
            reads += 1
            return text == "1234" && scenario != "wrongValue" && (scenario != "lateEdit" || reads == 1)
        } }
    }
    bridge.record(id:"form",mapping:mapping)
    let act = Act(frameID:"form",commands:[click,.type("1234"),.click(x:540,y:300,button:.left,count:1)])
    // A button that is called Send, Submit or Steer when the act arrives has its one card first (SPEC 1.12). A field
    // of that name, or a name that shows up later, has none.
    let card = button && ["send","submit","steer"].contains(scenario)
    if card {
        #expect(await bridge.run(act).results == [.confirm,.confirm,.confirm] && sink.log.isEmpty)
        #expect(await bridge.approve(act) { _ in true })
    }
    let result = await bridge.run(act,confirmed:card)
    let clicks = sink.log.filter { $0.kind == .mouseDown }.count
    // Focus and a value that never reads back hold nothing. The result says it.
    #expect(result.results == [.ok,.ok,.ok] && clicks == 2)
    #expect(sink.log.filter { $0.kind == .keyDown }.compactMap(\.text).joined() == "1234")
    #expect((result.note?.contains("Posted 4 of 4 characters") == true) == (scenario == "wrongValue"))
    #expect(bridge.verifiedEdit == !["wrongValue","uncertain"].contains(scenario))
}

@Test func blankCodexComposerReplacesItsAccessibilityPlaceholder() throws {
    let text = String(repeating:"x",count:1391) + "\n\n" + String(repeating:"é",count:779)
    let invalid = DesktopSafety.plannedEdit("a",selection:NSRange(location:5,length:0),text:text,paired:true)
    #expect(invalid == nil)
    #expect(!DesktopSafety.EditorRead.Failure.range.maySettle)
    let first = NSRange(location:0,length:0)
    for initial in ["", "\n", "\u{a0}"] {
        let plan = try #require(DesktopSafety.plannedEdit(initial,selection:first,text:text,paired:true))
        #expect(plan.expected.count == 2172)
        #expect(plan.expected == text)
        #expect(plan.replacesAll)
    }
    for initial in ["x", " x", "\n\n", "🐛", "keep\n"] {
        let plan = try #require(DesktopSafety.plannedEdit(initial,selection:first,text:text,paired:true))
        #expect(plan.expected == text + initial)
        #expect(!plan.replacesAll)
    }
    #expect(DesktopSafety.plannedEdit("\n",selection:first,text:text,paired:false)?.expected == text + "\n")
    #expect(DesktopSafety.plannedEdit("\n",selection:NSRange(location:1,length:0),text:text,paired:true)?.expected == "\n" + text)
}

@Test func nestedAssistantToolbarRequiresOneLocalEditorAndOneSubmit() {
    let roles = [0:"AXWebArea",1:"AXGroup",2:"AXGroup",3:"AXTextArea",4:"AXGroup",5:"AXButton",
                 6:"AXTextArea",7:"AXButton",8:"AXToolbar"]
    func button(_ extras:[Int], outer:Bool = false) -> Int? {
        let tree = [0:[1,4],1:outer ? [2] : [2,4],2:[3],4:[8],8:[5]+extras]
        return DesktopSafety.submissionControl(field:3,parent:{ [3:2,2:1,1:0][$0] },
            children:{ tree[$0] ?? [] },role:{ roles[$0]! },action:{ _ in "Send" })?.0
    }
    #expect(button([]) == 5)
    #expect(button([6]) == nil)
    #expect(button([7]) == nil)
    #expect(button([],outer:true) == nil)
}

@Test func electronHitMustResolveToTheReviewedButton() {
    func matches(_ samples:[Int]) -> Bool {
        var hits = samples.makeIterator()
        return DesktopSafety.hitsButton(2,hit:{ hits.next() },
            parent:{ [2:1,3:2,4:1][$0] },
            role:{ [1:"AXGroup",2:"AXButton",3:"AXImage",4:"AXButton"][$0] ?? "" })
    }
    #expect(matches([1,3]))
    #expect(matches([2]))
    #expect(!matches([1,1]))
    #expect(!matches([4,3]))
    #expect(!matches([1,4]))
    #expect(!matches([]))
}

@Test func wholeEditorRangeUsesUTF16() {
    let short = "Compare 🫐", full = short + "\n\n1. https://example.test/item\n\n2. $26,166"
    let count = full.utf16.count
    for value in [nil,short] {
        #expect(DesktopSafety.editorText(value:value,count:count) { $0 == count ? full : nil } == full)
        #expect(DesktopSafety.editorText(value:value,count:count) { _ in short } == nil)
        #expect(DesktopSafety.editorText(value:value,count:count) { _ in nil } == nil)
    }
    #expect(DesktopSafety.editorText(value:full,count:0) { _ in full } == nil)
    #expect(DesktopSafety.editorText(value:full,count:short.utf16.count) { _ in short } == short)
    #expect(DesktopSafety.editorText(value:full,count:short.utf16.count) { _ in full } == nil)
    #expect(DesktopSafety.editorText(value:full,count:count) { _ in short } == full)
    #expect(DesktopSafety.editorText(value:short,count:nil) { _ in full } == short)
}

// The same keys can submit a search or send a message. The model says which: declared as a send the batch waits
// for its card, and otherwise it runs, whatever kind of field has the keyboard. Observe the actual event stream,
// including prefixes, so a silent refusal cannot pass as safe.
@Test(arguments: ["New Year's events in San Francisco", "Museum hours"],
      ["tab", "address", "click", "bare", "split"])
@MainActor func ordinarySearchAndMessageBoundary(query: String, path: String) async throws {
    for (message, field) in [(false, false), (false, true), (true, false), (true, true)] {
        let effect = message ? "external" : "none"
        let sink = Sink()
        let bridge = ToolBridge(executor: TandemInput.Executor(testSink: sink),
                                layout: { [screen] }, front: { 17 },
                                messageField: { _ in field })
        func typed() -> String {
            sink.log.filter { $0.kind == .keyDown }.compactMap(\.text).joined()
        }
        let enter = Command.key(["return"])
        bridge.record(id: "start", mapping: mapping)
        if path == "split" {
            // No readable editor. A separate edit needs no submission proof.
            let edit = Act(frameID: "start", commands: [.key(["cmd","l"]), .type(query)])
            #expect(await bridge.run(edit).results == [.ok, .ok])
            #expect(typed() == query)
            #expect(!sink.log.contains { $0.key == "return" })
            bridge.record(id: "next", mapping: mapping)
            let submit = try declared([enter], frame: "next", effect)
            #expect(await bridge.run(submit).results == (message ? [.confirm] : [.ok]))
        } else {
            // A readable field confirms the inserted text before activation.
            bridge.insertionCheck = { value in { typed() == value } }
            let prefix: [Command]
            switch path {
            case "tab": prefix = [.key(["cmd","t"])]
            case "address": prefix = [.key(["cmd","l"])]
            case "click": prefix = [click]
            default: prefix = []
            }
            let commands = prefix + [.type(query), enter]
            let result = await bridge.run(try declared(commands, frame: "start", effect))
            #expect(result.results == Array(repeating: message ? .confirm : .ok, count: commands.count))
            if message { #expect(sink.log.isEmpty) }
        }
        #expect(typed() == (message && path != "split" ? "" : query))
        let returns = sink.log.filter { $0.kind == .keyDown && $0.key == "return" }
        #expect(returns.count == (message ? 0 : 1))
    }
}

@Test(arguments:["tab","address","click","bare","partial","persistent","takeover","front","display","message","newFrame",
                 "otherKey","otherShortcut"])
@MainActor func combinedEditReadsBeforePosting(_ scenario: String) async {
    let sink = Sink(), input = TandemInput.Executor(testSink:sink)
    var pid: pid_t = 17, reads = 0, screens = [screen]
    let bridge = ToolBridge(executor:input,layout:{ screens },front:{pid},
                            messageField:{ _ in scenario == "message" && reads > 0 })
    let query = scenario == "tab" ? "New Year's events in San Francisco" : "Museum hours"
    var earlier = ""
    let prefix: [Command]
    switch scenario {
    case "click": prefix = [click]
    case "bare": prefix = []
    case "partial": prefix = [.type("A")]; earlier = "A"
    case "address": prefix = [.key(["cmd","l"])]
    case "otherKey": prefix = [.key(["escape"])]
    case "otherShortcut": prefix = [.key(["cmd","a"])]
    default: prefix = [.key(["cmd","t"])]
    }
    func typed() -> String { sink.log.filter { $0.kind == .keyDown }.compactMap(\.text).joined() }
    bridge.insertionCheck = { value in
        if value == "A" { return { typed() == "A" } }
        reads += 1
        if scenario == "front" { pid = 19 }
        if scenario == "display" { screens[0].scale = 1 }
        if scenario == "takeover" { input.cancelBatch() }
        if scenario == "newFrame" { bridge.record(id:"other",mapping:mapping) }
        if reads == 1 || scenario == "persistent" { return nil }
        return { typed() == value }
    }
    bridge.record(id:"initial",mapping:mapping)
    let result = await bridge.run(Act(frameID:"initial",commands:prefix + [.type(query),.key(["return"])]))
    bridge.insertionCheck = nil
    // One read, then the text. A field that cannot be read is typed into all the same, and so is one
    // in an app that came to the front by itself.
    let success = !["display","takeover"].contains(scenario)
    #expect(reads == 1 && typed() == (success ? earlier + query : earlier))
    #expect(result.posted_characters == typed().count)
    #expect(sink.log.filter { $0.kind == .keyDown && $0.key == "return" }.count == (success ? 1 : 0))
    #expect(sink.log.filter { $0.kind == .keyDown && $0.key == "t" }.count == (prefix == [.key(["cmd","t"])] ? 1 : 0))
    #expect(sink.log.filter { $0.kind == .mouseDown }.count == (scenario == "click" ? 1 : 0))
    if success {
        #expect(result.results == Array(repeating:.ok,count:prefix.count + 2))
    } else if scenario == "takeover" {
        #expect(result.results == [.ok,.interrupted,.interrupted])
    } else {
        #expect(result.results == [.ok,.stale,.stale])
    }
}

@Test(arguments:["field","window","lost","value","same","protected","mismatch","role","changed","range",
                 "focus","owner","app","selection","missingValue"])
func editorReadKeepsFirstTarget(_ scenario: String) {
    let read = DesktopSafety.EditorRead()
    let w = AXUIElementCreateApplication(1111), f = AXUIElementCreateApplication(2222)
    let other = AXUIElementCreateApplication(3333)
    #expect(read.observe(window:w,field:nil))
    #expect(read.observe(window:w,field:f))
    #expect(read.observe(value:"original"))
    switch scenario {
    case "field": #expect(!read.observe(window:w,field:other))
    case "window": #expect(!read.observe(window:other,field:f))
    case "lost": #expect(!read.observe(window:w,field:nil))
    case "value": #expect(!read.observe(value:"different"))
    case "selection": #expect(DesktopSafety.EditorRead.Failure.selection.maySettle)
    case "missingValue": #expect(DesktopSafety.EditorRead.Failure.value.maySettle)
    case "same":
        #expect(read.observe(window:w,field:f))
        #expect(read.observe(value:"original"))
    default:
        #expect(DesktopSafety.EditorRead.Failure(rawValue:scenario)?.maySettle == false)
    }
}

@Test(arguments:["cmd","shift","option","control"],["immediate","missing","message"])
@MainActor func modifiedReturnKeepsOriginalEvidenceRule(modifier: String, state: String) async throws {
    // "message": a message field has the keyboard. Only the declaration holds the shortcut there.
    for effect in state == "message" ? ["external","none"] : ["none"] { try await modifiedReturn(modifier,state,effect) }
}
@MainActor private func modifiedReturn(_ modifier: String, _ state: String, _ effect: String) async throws {
    let held = effect == "external"
    let sink = Sink()
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),
                            layout:{ [screen] },front:{17},messageField:{ _ in state == "message" })
    var reads = 0
    bridge.insertionCheck = { value in
        reads += 1
        if state == "missing" && reads == 1 { return nil }
        return { sink.log.filter { $0.kind == .keyDown }.compactMap(\.text).joined() == value }
    }
    bridge.record(id:"command",mapping:mapping)
    let result = await bridge.run(try declared([
        .key(["cmd","l"]), .type("Museum hours"), .key([modifier,"return"])
    ],frame:"command",effect))
    #expect(reads == (held ? 0 : 1))
    if held {
        #expect(result.results == [.confirm,.confirm,.confirm] && sink.log.isEmpty)
    } else {
        #expect(result.results == [.ok,.ok,.ok] && result.posted_characters == 12)
    }
    #expect(sink.log.filter { $0.kind == .keyDown && $0.key == "return" }.count == (held ? 0 : 1))
}

@Test @MainActor func allBatchTargetsRevealedBeforeApproval() async {
    let sink = Sink()
    var batches = [[CGPoint]]()
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{11})
    bridge.record(id:"test",mapping:mapping)
    bridge.clearPointers = { batches.append($0); return true }
    bridge.readActivation = { _,_ in .init(protected:!batches.isEmpty) }
    let result = await bridge.run(Act(frameID:"test",commands:[scroll,click]))
    #expect(batches == [[CGPoint(x:-490,y:-85),CGPoint(x:-250,y:50)]])
    #expect(result.results == [.confirm,.confirm] && sink.log.isEmpty)
    bridge.requireNewFrame()
    let stale = await bridge.run(Act(frameID:"test",commands:[click]))
    #expect(stale.results == [.stale] && batches.count == 1)
}

@MainActor @Test(arguments:["shortcut","group","unknown","foreign","return","confirmed","moved","partial",
                            "button","ambiguous","modifiedReturn","lateRisk","unicodeReturn","space","display"])
func onlyObservedSeparateWorkCanBeScoped(route:String) async throws {
    let input = TandemInput.Executor(testSink:Sink(),waitForInterruption:route == "partial")
    var owner:pid_t = 13, screens = [screen]
    let bridge = ToolBridge(executor:input,layout:{ screens },front:{ owner },targetAt:{ _ in
        let role = route == "button" ? "AXButton" : route == "ambiguous" ? "unknown" : "AXGroup"
        var hit = ClickTarget(app:"Browser",window:"Document",role:role,label:route == "lateRisk" ? "Send" : "",windowID:1)
        hit.ownerPID = route == "unknown" ? nil : route == "foreign" ? 9 : 13
        return hit
    })
    bridge.record(id:"f",mapping:mapping)
    bridge.insertionCheck = { _ in { true } }
    if route == "moved" { owner = 29 }
    if route == "display" { screens[0].scale = 1 }
    let commands:[Command?] = switch route {
    case "unicodeReturn": [.type("hello\u{2028}")]
    case "space": [.key(["space"])]
    case "modifiedReturn": [.key(["cmd","return"])]
    case "shortcut","moved","display": [.key(["cmd","n"])]
    case "partial","return": [.type("red blue"),.key(["return"])]
    default: [click]
    }
    let task = Task { await bridge.run(Act(frameID:"f",commands:commands),confirmed:route == "confirmed") }
    if route == "partial" {
        for _ in 0..<5000 where input.postedCharacters == 0 { await Task.yield() }
        input.cancelBatch()
    }
    let result = await task.value
    if route == "partial" { #expect(result.posted_characters == 1 && result.results == [.interrupted,.interrupted]) }
    // Another app in front after the picture changes nothing. A changed display stops the input.
    else { #expect(result.results.allSatisfy { $0 == (route == "display" ? .stale : .ok) }) }
    if let click = result.click {
        let output = try JSONEncoder().encode(click)
        #expect(try JSONDecoder().decode(ClickTarget.self,from:output).ownerPID == nil)
    }
}

// The first field read can fail before input
// or the value check can fail after the entire edit reached the field.
@MainActor @Test(arguments:["missing","posted","ready","composer"])
func contextSearchRecoveryPostsOnce(path: String) async throws {
    let sink = Sink()
    var composer = false
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{17},
                            messageField:{ _ in composer })
    let query = "New Year's events in San Francisco"
    func field() -> String { sink.log.filter { $0.kind == .keyDown }.compactMap(\.text).joined() }
    func returns() -> Int { sink.log.filter { $0.kind == .keyDown && $0.key == "return" }.count }
    if path != "missing" {
        bridge.insertionCheck = { value in { path == "ready" && field() == value } }
    }
    bridge.record(id:"initial",mapping:mapping)
    let first = await bridge.run(Act(frameID:"initial",commands:[.key(["cmd","l"]),.type(query),.key(["return"])]))
    if path == "ready" {
        #expect(first.results == [.ok,.ok,.ok] && field() == query && returns() == 1)
        return
    }
    // The whole request runs on the first attempt. The result says what could be read.
    #expect(first.results == [.ok,.ok,.ok] && returns() == 1 && first.posted_characters == query.count)
    if path == "missing" { #expect(first.note == nil && !bridge.verifiedEdit) }
    else {
        #expect(first.note == "Posted \(query.count) of \(query.count) characters. The field could not be read.")
    }
    #expect(field() == query)
    composer = path == "composer"
    bridge.record(id:"after",mapping:mapping)
    if composer {       // A message field has the keyboard now. Declared as a send, Return waits for its card.
        #expect(await bridge.run(try declared([.key(["return"])],frame:"after")).results == [.confirm])
        #expect(field() == query && returns() == 1)
    }
    let last = await bridge.run(Act(frameID:"after",commands:[.key(["return"])]))
    #expect(last.results == [.ok])
    #expect(field() == query && returns() == 2)
    #expect(sink.log.filter { $0.kind == .keyDown && $0.key == "l" }.count == 1)
}

@MainActor @Test(arguments:["opaque", "stable", "becomesReadable", "changedOnHover",
                            "lostOnHover", "lostDuringReview", "replay", "interrupted", "frameReused"])
func reviewedEvidenceAtDispatch(route:String) async {
    let sink = Sink(), input = TandemInput.Executor(testSink:sink)
    var body: String? = ["opaque","becomesReadable","changedOnHover","lostOnHover"].contains(route) ? nil : "original"
    let bridge = ToolBridge(executor:input,layout:{[screen]},front:{17},appName:{"Workspace"},
        targetAt:{ _ in ClickTarget(app:"Workspace",window:"Room",role:"AXButton",label:"↗",windowID:9) },
        focus:{ ("AXTextArea","","Room") },draft:{ body },
        validate:{ event in
            if event.kind == .mouseMove {
                if route == "changedOnHover" { body = "replacement" }
                if route == "lostOnHover" { body = nil }
            }
        })
    bridge.record(id:"f",mapping:mapping)
    let act = Act(frameID:"f",commands:[click])
    let decision = await bridge.review(act,inspectMessage:true) { _,_ in
        if route == "lostDuringReview" { body = nil }
        return true
    }
    #expect(decision == .approved)
    if route != "opaque" { body = "original" }
    if route == "interrupted" { input.cancelBatch() }
    if route == "frameReused" {
        bridge.record(id:"f",mapping:Mapping(shotW:500,shotH:300,display:screen))
    }
    let result = await bridge.run(act,confirmed:true)
    // What the draft reads never matters to the press. The picture and the user do.
    let allowed = !["interrupted","frameReused"].contains(route)
    #expect(result.results == [allowed ? .ok : route == "frameReused" ? .invalid : .stale])
    if route == "replay" { #expect(await bridge.run(act,confirmed:true).results == [.stale]) }
    #expect(sink.log.filter { $0.kind == .mouseDown }.count == (allowed ? 1 : 0))
}

@MainActor @Test(arguments:["same","differentKey","differentAction","otherClick"])
func approvalBindsActualAction(route:String) async {
    let sink = Sink(), input = TandemInput.Executor(testSink:sink)
    let bridge = ToolBridge(executor:input,layout:{[screen]},front:{17})
    bridge.record(id:"f",mapping:mapping)
    let reviewed = Act(frameID:"f",commands:[click])
    #expect(await bridge.approve(reviewed) { _ in true })
    let command:Command = switch route {
    case "differentKey": .key(["return"])
    case "differentAction": .type("replacement")
    case "otherClick": .click(x:300,y:300,button:.left,count:1)
    default: click
    }
    let result = await bridge.run(Act(frameID:"f",commands:[command]),confirmed:true)
    #expect(result.results == [route == "same" ? .ok : .stale])
    #expect(sink.log.isEmpty == (route != "same"))
}

@Test(arguments:[" ", "\t", "\n", "\u{a0}", "\n\n", "a\n", "\n ", "\r\n"])
func paragraphEditPreservesActualContent(initial:String) throws {
    let text = "題\n\nhttps://example.test/path\n\nTail "
    let atStart = NSRange(location:0,length:0)
    for paired in [true,false] {
        let plan = try #require(DesktopSafety.plannedEdit(initial,selection:atStart,text:text,paired:paired))
        let empty = paired && (initial == "\n" || initial == "\u{a0}")
        #expect(plan.expected == (empty ? text : text + initial))
        #expect(plan.replacesAll == empty)
    }
}

// A corrected message of 72 characters reaches the field whole on the first attempt, whether the
// field can be read at once, later or never. After an interruption in the middle the result says
// how much went in and what the field reads, and the rest completes it.
@MainActor @Test(arguments:["immediate","late","never","missing","interrupted","interruptedUnread"])
func correctedDraftArrivesWhole(route:String) async throws {
    let whole = "Could we move the review to Tuesday at 3:15 pm? Room 204 is free then. 👍"
    try #require(whole.count == 72)
    let sink = Sink(), input = TandemInput.Executor(testSink:sink), cut = route.hasPrefix("interrupted")
    func field() -> String { sink.log.filter { $0.kind == .keyDown }.compactMap(\.text).joined() }
    var reads = 0
    let bridge = ToolBridge(executor:input,layout:{ [screen] },front:{17},
        draft:{ route == "interruptedUnread" || route == "never" ? nil : field() },
        validate:{ event in
            if cut, event.kind == .keyDown, event.text != nil, field().count == 40, input.generation == 0 { input.cancelBatch() }
        })
    if route != "missing" {
        bridge.insertionCheck = { text in {
            reads += 1
            return route == "late" ? reads > 2 : route != "never" && field().hasSuffix(text)
        } }
    }
    bridge.record(id:"f",mapping:mapping)
    let first = await bridge.run(Act(frameID:"f",commands:[.type(whole)]))
    if !cut {
        #expect(first.results == [.ok] && first.posted_characters == 72 && field() == whole)
        #expect(first.note == (route == "never" ? "Posted 72 of 72 characters. The field could not be read." : nil))
        return
    }
    #expect(first.results == [.interrupted] && first.posted_characters == 40 && field() == String(whole.prefix(40)))
    #expect(first.note?.contains("Posted 40 of 72 characters.") == true)
    #expect(first.note?.contains("The field now reads: ") == (route == "interrupted"))
    // The model reads that and types the rest on the next picture.
    bridge.record(id:"g",mapping:mapping)
    #expect(await bridge.run(Act(frameID:"g",commands:[.type(String(whole.dropFirst(first.posted_characters!)))])).results == [.ok])
    #expect(field() == whole)
}
