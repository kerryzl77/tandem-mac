import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput

private let screen = DisplayGeometry(id: 1, x: -500, y: -100, widthPt: 500, heightPt: 300, scale: 2)
private let mapping = Mapping(shotW: 1000, shotH: 600, display: screen)
private let click = Command.click(x: 500, y: 300, button: .left, count: 1)
private let scroll = Command.scroll(x: 20, y: 30, dx: 0, dy: 80)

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
    var send = false
    var editing = false
    let hold: Bool
    lazy var input = TandemInput.Executor(testSink:sink,waitForInterruption:hold)
    lazy var bridge = ToolBridge(executor: input, layout: { [unowned self] in layout },
        front: { [unowned self] in front }, editing: { [unowned self] in editing }, sendLike: { [unowned self] _ in send })
    init(hold: Bool = false) { self.hold = hold; bridge.record(id: "f", mapping: mapping) }
    func run(_ commands: [Command?], _ id: String = "f") async -> [CommandResult] {
        await bridge.run(Act(frameID: id, commands: commands)).results
    }
}

@Test @MainActor func invalidBatchesRunNothing() async throws {
    let r = Rig()
    #expect(await r.run([]) == [.invalid])
    #expect(await r.run([click]) == [.stale])
    let invalid: [[Command?]] = [
        [click, .wait(1), .wait(1), scroll], [click, click], [.key(["cmd","return"]), click],
        [.openApp("TextEdit"), .wait(0)], [click, nil], [click, .wait(5001)], [click, .wait(-1)],
        [.type("x"), .click(x: 1000, y: 0, button: .left, count: 1)],
        [.click(x: 1, y: 1, button: .left, count: 3)], [.type("x"), .scroll(x: 0, y: -1, dx: 0, dy: 1)]
    ]
    for batch in invalid {
        r.bridge.record(id: "f", mapping: mapping)
        let result = await r.run(batch)
        #expect(result == Array(repeating: .invalid, count: batch.count))
    }
    r.bridge.record(id: "f", mapping: mapping)
    r.send = true
    #expect(await r.run([click, scroll]) == [.invalid, .invalid])
    r.bridge.record(id: "f", mapping: mapping)
    #expect(await r.run([click]) == [.confirm])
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
    for i in 1...63 { r.bridge.record(id: "f\(i)", mapping: mapping) }
    #expect(await r.run([.wait(0)]) == [.ok])
    r.bridge.record(id: "f64", mapping: mapping)
    #expect(await r.run([click]) == [.stale])
    #expect(await r.run([click], "unknown") == [.stale])
    r.front = 22
    #expect(await r.run([.wait(0), .type("blocked"), click], "f64") == [.ok, .stale, .stale])
    r.layout[0].scale = 1
    #expect(await r.run([click], "f64") == [.stale])
    #expect(r.sink.log.isEmpty)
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

@Test @MainActor func confirmedSendRechecksContext() async {
    let r = Rig()
    r.send = true
    let action = Act(frameID: "f", commands: [click])
    #expect(await r.bridge.run(action).results == [.confirm])
    r.front = 99
    #expect(await r.bridge.run(action, confirmed: true).results == [.stale])
    #expect(r.sink.log.isEmpty)
    r.front = 17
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
        }
        #expect(await r.run([click]) == [.stale])
        r.bridge.record(id: "result", mapping: mapping)
        r.bridge.record(id: "look", mapping: mapping)
        for id in ["f", "result"] {
            #expect(await r.run([click, .type("no"), .key(["a"])], id) == [.stale, .stale, .stale])
        }
        #expect(r.sink.log.isEmpty)
        #expect(await r.run([click], "look") == [.ok])
    }
}

@Test @MainActor func failedOpenCannotClickEvenOnNewImage() async {
    let r = Rig()
    // The injected executor has no workspace, so launching always fails.
    #expect(await r.run([.openApp("Example")]) == [.failed])
    r.bridge.record(id: "f2", mapping: mapping)
    #expect(await r.run([click], "f") == [.stale])
    #expect(await r.run([click], "f2") == [.stale])
    #expect(await r.run([.wait(0)], "f2") == [.ok])
    #expect(await r.run([.type("x")], "f2") == [.stale])
    #expect(r.sink.log.isEmpty)
}

@Test @MainActor func reportsCrossAppTargetWithoutBlocking() async {
    let sink = Sink()
    let target = ClickTarget(app: "Other", window: "Before click", role: "AXButton", label: "OK", windowID: 10)
    let bridge = ToolBridge(executor: TandemInput.Executor(testSink: sink), layout: { [screen] },
        front: { 11 }, appName: { "Front" }, targetAt: { _ in target }, sendLike: { _ in false })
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

@Test @MainActor func returnOnlyPermitsWaiting() async {
    let r = Rig()
    #expect(await r.run([.key(["return"]),.wait(0),.wait(1)]) == [.ok,.ok,.ok])
    #expect(await r.run([.key(["return"]),.wait(0),.type("x")]) == [.invalid,.invalid,.invalid])
}

@Test @MainActor func multilineBatchExplainsHowToRetry() async throws {
    let r = Rig()
    r.editing = true
    let json = #"{"frame_id":"f","commands":[{"do":"type","text":"apples\nbread\nmilk"},{"do":"key","chord":"cmd+a"},{"do":"key","chord":"cmd+b"}]}"#
    let act = try JSONDecoder().decode(Act.self, from: Data(json.utf8))
    let rejected = await r.bridge.run(act)
    #expect(rejected.results == [.invalid, .invalid, .invalid])
    #expect(r.sink.log.isEmpty && rejected.posted_characters == 0)
    let note = try #require(rejected.note)
    #expect(note.contains("line break") && note.contains("separate act"))
    r.bridge.record(id:"g", mapping:mapping)
    #expect(await r.run([act.commands[0]], "g") == [.ok])
    r.bridge.record(id:"h", mapping:mapping)
    #expect(await r.run(Array(act.commands.dropFirst()), "h") == [.ok, .ok])
}

@Test @MainActor func deletionChecksTextFocus() async {
    for key in ["delete","forwarddelete"] {
        let r = Rig()
        #expect(await r.run([.key([key])]) == [.confirm])
        #expect(r.sink.log.isEmpty)
        r.editing = true
        r.bridge.record(id:"g",mapping:mapping)
        #expect(await r.run([.key([key])],"g") == [.ok])
    }
}

@Test func composerHeuristics() {
    #expect(DesktopSafety.composer(role:"AXTextArea",metadata:"Write a message…",sendNearby:false))
    #expect(DesktopSafety.composer(role:"AXTextField",metadata:"回复",sendNearby:false))
    #expect(DesktopSafety.composer(role:"AXTextField",metadata:"",sendNearby:true))
    #expect(!DesktopSafety.composer(role:"AXTextArea",metadata:"Editor",sendNearby:false))
    #expect(!DesktopSafety.composer(role:"AXButton",metadata:"Send message",sendNearby:true))
}

@Test @MainActor func messageReturnBlocksWholeBatchAndRechecks() async {
    let sink = Sink(), input = TandemInput.Executor(testSink:sink)
    var focused = true, pid: pid_t = 11
    let bridge = ToolBridge(executor:input,layout:{ [screen] },front:{pid},appName:{"Local"},
                            messageField:{ focused || $0 != nil },sendLike:{ _ in false })
    bridge.record(id:"test",mapping:mapping)
    let act = Act(frameID:"test",commands:[.type("test"),.key(["return"]),.wait(1)])
    #expect(await bridge.run(act).results == [.confirm,.confirm,.confirm])
    focused = false
    #expect(await bridge.run(Act(frameID:"test",commands:[click,.key(["return"])])).results == [.confirm,.confirm])
    #expect(sink.log.isEmpty)
    let approved = await bridge.approve(act) { label in
        #expect(label.contains("return") && label.contains("Local"))
        pid = 20
        return true
    }
    #expect(!approved && sink.log.isEmpty)
}

@Test @MainActor func lateMessageFocusNeverReplaysText() async {
    let sink = Sink()
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{11},
                            messageField:{ _ in !sink.log.isEmpty },sendLike:{ _ in false })
    bridge.record(id:"test",mapping:mapping)
    let result = await bridge.run(Act(frameID:"test",commands:[.type("x"),.key(["return"])]))
    #expect(result.results == [.ok,.failed])
    #expect(!sink.log.contains { $0.key == "return" })
}

@Test @MainActor func revealBeforeConfirmChecks() async {
    let sink = Sink()
    var covered = true
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },
                            front:{11},sendLike:{ _ in !covered })
    bridge.record(id:"test",mapping:mapping)
    bridge.clearPointer = { point in
        #expect(point == CGPoint(x:-250,y:50))
        covered = false
        return true
    }
    let result = await bridge.run(Act(frameID:"test",commands:[click]))
    #expect(result.results == [.confirm] && sink.log.isEmpty)
}

@Test @MainActor func unicodeReturnRequiresApprovalBeforeAnyPrefix() async {
    let sink = Sink()
    var composer = true
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{11},
                            messageField:{ composer || $0 != nil },sendLike:{ _ in false })
    bridge.record(id:"f",mapping:mapping)
    for newline in ["\n", "\r", "\r\n", "\u{3}", "\u{2028}", "\u{2029}", "\u{85}"] {
        let act = Act(frameID:"f",commands:[.type("a\(newline)b"),.wait(1)])
        #expect(await bridge.run(act).results == [.confirm,.confirm])
    }
    composer = false
    let move = Act(frameID:"f",commands:[click,.type("test\r")])
    #expect(await bridge.run(move).results == [.confirm,.confirm])
    #expect(sink.log.isEmpty)
    #expect(await bridge.run(Act(frameID:"f",commands:[.type("a\nb")])).results == [.ok])
}

@Test @MainActor func lateFocusStopsUnicodeReturnAndButtonActivation() async {
    for command in [Command.type("x\r"), .key(["space"])] {
        let sink = Sink()
        let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{11},
                                messageField:{ _ in !sink.log.isEmpty },
                                focus:{ sink.log.isEmpty || command != .key(["space"]) ? ("","","") : ("AXButton","Pay","Checkout") },
                                sendLike:{ _ in false })
        bridge.record(id:"f",mapping:mapping)
        let act = Act(frameID:"f",commands:command == .key(["space"]) ? [click,command] : [command])
        #expect(await bridge.run(act).results.last == .failed)
        #expect(!sink.log.contains { $0.text == "\r" || $0.key == "space" })
    }
}

@Test @MainActor func approvalShowsWholeBatchTextAndDestination() async {
    let sink = Sink()
    var name = "Message"
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{11},
                            appName:{"Local"},targetAt:{ _ in
        ClickTarget(app:"Local",window:"Draft 3",role:"AXTextField",label:name,windowID:4)
    },sendLike:{ _ in false })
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
    #expect(!allowed && sink.log.isEmpty)
}

@Test @MainActor func returnAndSpaceOnRiskyButtons() async {
    let sink = Sink()
    var name = "Send"
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{ [screen] },front:{11},
                            appName:{"Local"},focus:{ ("AXButton",name,"Draft") },sendLike:{ _ in false })
    bridge.record(id:"f",mapping:mapping)
    for button in ["Send","Delete item","PAY"] {
        name = button
        for key in ["return","space"] {
            let act = Act(frameID:"f",commands:[.key([key])])
            #expect(await bridge.run(act).results == [.confirm])
            #expect(bridge.approvalTarget(act).label.contains(button))
        }
    }
    #expect(sink.log.isEmpty)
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
    for scenario in ["ok","moved","send","lateSend","window","focus","missing","old","duplicate","mixed","approved","takeover"] {
        let sink = Sink(), app: pid_t = 17
        let input = TandemInput.Executor(testSink:sink)
        func committed() -> Bool { sink.log.contains { $0.kind == .mouseUp } }
        let bridge = ToolBridge(executor:input,layout:{[screen]},
            front:{ scenario == "focus" && committed() ? 22 : app },appName:{"Shop"},
            targetAt:{ point in
                if scenario == "missing" { return nil }
                let changed = scenario == "moved" && committed()
                return ClickTarget(app:"Shop",window:"Stock",role:"AXButton",
                                   label:changed ? "Next" : "+",windowID:scenario == "window" && point.x > -250 ? 2 : 1)
            },sendLike:{ point in
                point.x > -250 && (scenario == "send" || (scenario == "lateSend" && committed()))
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
        case "ok": #expect(result.results == [.ok,.ok,.ok] && downs == 3)
        case "moved","lateSend","focus":
            #expect(result.results == [.ok,.stale,.stale] && downs == 1)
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
            let label = ["submit":"Submit","steer":"Steer"][scenario] ?? "Pickup"
            return ClickTarget(app:"Form",window:"Plan",
                role:button && second(point) ? "AXButton" : "AXTextField",
                label:second(point) ? (changed ? "New" : label) : "Tray",windowID:1)
        },messageField:{ _ in scenario == "composer" },focus:{ ("AXTextField",scenario == "wrongFocus" ? "Other" : "Tray","Plan") },
        sendLike:{ point in second(point) && (scenario == "send" || (scenario == "lateSend" && sink.log.contains { $0.kind == .keyDown })) })
    var reads = 0
    if scenario != "uncertain" {
        bridge.insertionCheck = { text in {
            reads += 1
            return text == "1234" && scenario != "wrongValue" && (scenario != "lateEdit" || reads == 1)
        } }
    }
    bridge.record(id:"form",mapping:mapping)
    let result = await bridge.run(Act(frameID:"form",commands:[click,.type("1234"),.click(x:540,y:300,button:.left,count:1)]))
    let clicks = sink.log.filter { $0.kind == .mouseDown }.count
    switch scenario {
    case "ok": #expect(result.results == [.ok,.ok,.ok] && clicks == 2)
    case "wrongFocus","uncertain":
        #expect(clicks == 1 && !sink.log.contains { $0.kind == .keyDown })
    case "moved","wrongValue","lateSend","lateEdit":
        #expect(clicks == 1 && sink.log.contains { $0.kind == .keyDown } && result.results.last != .ok)
    default: #expect(sink.log.isEmpty)
    }
}

@Test func blankCodexComposerReplacesItsAccessibilityPlaceholder() throws {
    let text = String(repeating:"x",count:1391) + "\n\n" + String(repeating:"é",count:779)
    let first = NSRange(location:0,length:0)
    for initial in ["", "\n", "\u{a0}"] {
        let plan = try #require(DesktopSafety.plannedEdit(initial,selection:first,text:text,codex:true))
        #expect(plan.expected.count == 2172)
        #expect(plan.expected == text)
        #expect(plan.replacesAll)
    }
    for initial in ["x", " x", "\n\n", "🐛", "keep\n"] {
        let plan = try #require(DesktopSafety.plannedEdit(initial,selection:first,text:text,codex:true))
        #expect(plan.expected == text + initial)
        #expect(!plan.replacesAll)
    }
    #expect(DesktopSafety.plannedEdit("\n",selection:first,text:text,codex:false)?.expected == text + "\n")
    #expect(DesktopSafety.plannedEdit("\n",selection:NSRange(location:1,length:0),text:text,codex:true)?.expected == "\n" + text)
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
