import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput

@MainActor
private final class DraftSink: EventPoster {
    var events: [OSEvent] = []
    func post(_ event: OSEvent) { events.append(event) }
    var clicked: Bool { events.contains { $0.kind == .mouseUp } }
    var keys: [OSEvent] { events.filter { $0.kind == .keyDown } }

    func run(_ commands: [Command?], clickMovesFocus: Bool) async -> [CommandResult] {
        await run(Act(frameID: "draft", commands: commands), clickMovesFocus: clickMovesFocus)
    }
    func run(_ act: Act, clickMovesFocus: Bool) async -> [CommandResult] {
        let screen = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 500, heightPt: 300, scale: 1)
        let mapping = Mapping(shotW: 500, shotH: 300, display: screen)
        let bridge = ToolBridge(executor: TandemInput.Executor(testSink: self),
                                layout: { [screen] }, front: { 11 },
                                messageField: { point in point == CGPoint(x: 42, y: 75) },
                                focus: { [self] in
                                    clicked && clickMovesFocus ? ("AXTextArea", "Message", "Draft")
                                                              : ("AXButton", "Send", "Draft")
                                })
        bridge.record(id: "draft", mapping: mapping)
        return await bridge.run(act).results
    }
}

private let composerClick = Command.click(x: 42, y: 75, button: .left, count: 1)

@Test @MainActor func draftAfterComposerClickDoesNotInheritSendFocus() async {
    let sink = DraftSink()
    let text = "Write a muffin recipe"
    let results = await sink.run([composerClick, .type(text)], clickMovesFocus: true)
    #expect(results == [.ok, .ok])
    #expect(sink.clicked)
    #expect(sink.keys.compactMap(\.text).joined() == text)
}

@Test @MainActor func aStillFocusedSendNeverHoldsTheNextCommand() async {
    for command in [Command.type("new draft"), .key(["space"])] {
        let sink = DraftSink()
        let results = await sink.run([composerClick, command], clickMovesFocus: false)
        #expect(results == [.ok, .ok])
        #expect(sink.clicked)
        #expect(!sink.keys.isEmpty)
    }
}

// A send that the model declares waits as a whole, the click into the message field included. Undeclared, the
// same commands run in order.
@Test @MainActor func composerClickCannotBypassSubmissionReview() async throws {
    let place = #"{"do":"click","x":42,"y":75}"#
    for (commands, wire) in [([composerClick, .type("new draft"), .key(["return"])],
                              place + #",{"do":"type","text":"new draft"},{"do":"key","chord":"return"}"#),
                             ([composerClick, .type("new draft\n")], place + #",{"do":"type","text":"new draft\n"}"#)] {
        let sink = DraftSink()
        let act = try JSONDecoder().decode(Act.self, from: Data(
            #"{"frame_id":"draft","effect":"external","commands":[\#(wire)]}"#.utf8))
        #expect(act.commands == commands)
        #expect(await sink.run(act, clickMovesFocus: true) == Array(repeating: .confirm, count: commands.count))
        #expect(sink.events.isEmpty)
        let direct = DraftSink()
        #expect(await direct.run(commands, clickMovesFocus: true) == Array(repeating: .ok, count: commands.count))
        #expect(direct.clicked && direct.keys.compactMap(\.text).joined().hasPrefix("new draft"))
    }
    // Plain text submits nothing, wherever the focus is.
    let sink = DraftSink()
    #expect(await sink.run([.type("new draft")], clickMovesFocus: true) == [.ok])
}

@Test @MainActor func discoverProductByWholeBundleComponents() {
    let id = "com.openai.codex"
    #expect(AppLaunch.matches("Codex", bundleID: id))
    #expect(AppLaunch.matches(" OpenAI  CODEX ", bundleID: id))
    #expect(!AppLaunch.matches("Codex", bundleID: "com.openai.codexbar"))
    #expect(!AppLaunch.matches("Codex", bundleID: "com.openai.codex.helper"))
    #expect(!AppLaunch.matches("OpenAI Codex", bundleID: "com.other.codex"))
    #expect(!AppLaunch.matches(" ", bundleID: id))
}

@Test @MainActor func refuseAmbiguousHostInsteadOfChoosingFirst() throws {
    let first = URL(fileURLWithPath: "/Applications/Host.app")
    let second = URL(fileURLWithPath: "/Applications/Other.app")
    #expect(try AppLaunch.unique([first], name: "Codex") == first)
    #expect(throws: InputFailure.unavailable("Several apps match this name.")) {
        try AppLaunch.unique([first, second], name: "Codex")
    }
    #expect(throws: InputFailure.unavailable("Application not found: Codex")) {
        try AppLaunch.unique([], name: "Codex")
    }
}
