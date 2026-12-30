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
        let screen = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 500, heightPt: 300, scale: 1)
        let mapping = Mapping(shotW: 500, shotH: 300, display: screen)
        let bridge = ToolBridge(executor: TandemInput.Executor(testSink: self),
                                layout: { [screen] }, front: { 11 },
                                messageField: { point in point == CGPoint(x: 42, y: 75) },
                                focus: { [self] in
                                    clicked && clickMovesFocus ? ("AXTextArea", "Message", "Draft")
                                                              : ("AXButton", "Send", "Draft")
                                }, sendLike: { _ in false })
        bridge.record(id: "draft", mapping: mapping)
        return await bridge.run(Act(frameID: "draft", commands: commands)).results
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

@Test @MainActor func sendStillFocusedAfterComposerClickBlocksActivation() async {
    for command in [Command.type("new draft"), .key(["space"])] {
        let sink = DraftSink()
        let results = await sink.run([composerClick, command], clickMovesFocus: false)
        #expect(results == [.ok, .failed])
        #expect(sink.clicked)
        #expect(sink.keys.isEmpty)
    }
}

@Test @MainActor func composerClickCannotBypassSubmissionReview() async {
    for commands in [[composerClick, .type("new draft"), .key(["return"])],
                     [composerClick, .type("new draft\n")], [.type("new draft")]] {
        let sink = DraftSink()
        let results = await sink.run(commands, clickMovesFocus: true)
        #expect(results == Array(repeating: .confirm, count: commands.count))
        #expect(sink.events.isEmpty)
    }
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
    #expect(throws: InputFailure.unavailable("Several apps match. Use the exact application name.")) {
        try AppLaunch.unique([first, second], name: "Codex")
    }
    #expect(throws: InputFailure.unavailable("Application not found: Codex")) {
        try AppLaunch.unique([], name: "Codex")
    }
}
