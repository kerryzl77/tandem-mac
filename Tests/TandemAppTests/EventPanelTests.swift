#if DEBUG
import AppKit
import ClockSupport
import Testing
@testable import TandemInput
import TandemCore
import TandemLive
@testable import TandemSession
@testable import TandemApp

@MainActor @Test(arguments:["accept","decline","refresh"])
func eventManualDraft(_ outcome:String) {
    let b = Bubble()
    b.render(.listening,nil,active:true)
    b.restoreDraft("Compare both routes")
    b.render(.waiting,"Publish the changes?",confirming:true,active:true)
    #expect(b.draft.isEmpty)
    if outcome == "refresh" {
        b.restoreDraft("y")
        b.render(.waiting,"Check the destination",confirming:true,active:true)
        #expect(b.draft == "y")
    } else {
        b.enter(outcome == "accept" ? "yes" : "no")
    }
    b.render(.thinking,nil,active:true)
    #expect(b.draft == "Compare both routes")
}

@MainActor @Test(arguments:["Send to Robin\nHello","Send (⌘Enter)\nTo Jordan\nAgenda.pdf\nReview the outline"])
func eventVisiblePreview(_ summary:String) {
    let timer = SendCountdown()
    timer.start(summary)
    func visible(_ view:NSView) -> String {
        if view.isHidden { return "" }
        if let text = view as? NSTextField { return text.stringValue }
        if let text = view as? NSTextView { return text.string }
        return view.subviews.map(visible).joined(separator:"\n")
    }
    for row in summary.components(separatedBy:"\n") { #expect(visible(timer).contains(row)) }
    timer.reset()
    #expect(!visible(timer).contains("Hello") && !visible(timer).contains("Agenda.pdf"))
}

@MainActor private final class PanelPeer: CountdownPanel, Brain, SessionLog, EventPoster {
    // Historical packet replay.
    var legacyActions = true
    let (events, stream) = AsyncStream<Data>.makeStream()
    var visible = true
    var ticks = [Int]()
    var summary = ""
    var finished = 0
    var shown = 0
    func beginCountdown(_ label: String, seconds: Int, at point: CGPoint?) {
        summary = label
        #expect(seconds == 5)
    }
    func countdown(_ seconds:Int) -> Bool {
        ticks.append(seconds)
        return visible
    }
    func endCountdown() { finished += 1 }
    func connect(key:String) async throws {}
    func send(_ event:Object) throws {}
    func close() { stream.finish() }
    func write(_ direction:String,_ event:Object) {
        if event["type"] as? String == "review_shown", event["timed"] as? Bool == true { shown += 1 }
    }
    func safe(_ text:String) -> String { text }
    func post(_ event:OSEvent) throws { Issue.record("Unexpected OS event") }
}

@MainActor @Test(arguments:["countdown","tab","button","escape","voice","unavailable","hidden","interrupted","escapeAtZero","escapeAfterTab","voiceThenTab","ownEscape","voiceAtZero","model","modelAfterVoice","modelAtZero"])
func eventControllerCountdown(_ source:String) async throws {
    _ = NSApplication.shared
    // "unavailable": another app owns Tab. "hidden": the panel reports that nobody can see it. Neither holds the send.
    let clock = ManualClock(), peer = PanelPeer(), app = Controller(clock:clock)
    app.shortcut.claimTab = { _,_ in source != "unavailable" }
    let executor = TandemInput.Executor(testSink:peer)
    let loop = Loop(executor:executor,log:peer)
    loop.clock = clock
    loop.tasksEnabled = true
    app.renderOffscreen = true
    app.offscreenCountdown = peer
    peer.visible = source != "hidden"
    app.attach(loop,executor:executor,voice:source.lowercased().contains("voice"))
    loop.onReady?()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:executor,layout:{[screen]},front:{1},appName:{"Chat"},
        targetAt:{ _ in ClickTarget(app:"Chat",window:"Chat",role:"AXButton",label:"Send",windowID:1) },
        messageField:{ _ in true },focus:{ ("AXTextArea","Message Robin","Chat") },
        draft:{"Hello"})
    let brain = LiveBrain(transport:peer,log:peer,capture:{
        bridge.record(id:"draft",mapping:Mapping(shotW:100,shotH:100,display:screen))
        return (Frame(id:"draft",bounds:CGRect(x:0,y:0,width:100,height:100),width:100,height:100),Data([1]),1)
    },execute:{ _,_ in Issue.record("Unexpected execution"); return BatchResult([.failed]) },confirm:{ _ in false })
    brain.clock = clock
    loop.attachTasks(brain)
    loop.attachRequests(brain)
    loop.enableTakeover(brain,bridge:bridge)
    defer { loop.stop(); brain.close(); app.detach() }
    try await loop.submit("Send Hello to Robin.")
    let args = #"{"frame_id":"draft","commands":[{"do":"click","x":25,"y":25}],"review":"routine_send","send":{"authority":"ordinary","kind":"message","recipient":"Robin","body":"Hello"}}"#
    let job = Task {
        await loop.review(args,bridge:bridge,denyRisky:false) { label in
            #expect(loop.timedReview)
            return await app.confirm(label)
        }
    }
    defer { job.cancel() }
    func until(_ check: () -> Bool) async throws {
        for _ in 0..<10000 { if check() { return }; await Task.yield() }
        try #require(check())
    }
    try await until { peer.shown > 0 || peer.finished > 0 }
    switch source {
    case "countdown","voice","unavailable","hidden":
        // Words reach the model. They change nothing about the card.
        if source == "voice" { loop.onSpeech?(); loop.onSpeechStandby?(); loop.onVoiceReply?("One moment."); loop.onAnswer?("One moment.") }
        for _ in 0..<5 {
            try await until { clock.waiting(in:.seconds(1)) }
            #expect(app.decision.pending)
            clock.advance(.seconds(1))
        }
    case "escapeAtZero","escapeAfterTab","ownEscape":
        // Resolve first, then deliver a physical press before the waiter resumes.
        if source == "escapeAfterTab" { app.bubble.reviewShortcut?() }
        else { app.decision.resolve(true,source:.countdown) }
        let tag: Int64 = source == "ownEscape" ? InputTag.value : 0
        let press = executor.consumeReviewEscape(.init(kind:.keyDown,keyCode:Keys.escapeKeyCode,userData:tag,time:1))
        #expect(press == (source != "ownEscape"))
        executor.observe(.init(kind:.keyUp,keyCode:Keys.escapeKeyCode,userData:tag,time:1.1))
    case "voiceAtZero":
        app.decision.resolve(true,source:.countdown)
        loop.onSpeech?(); loop.onSpeechStandby?()
    case "voiceThenTab":
        loop.onSpeech?(); loop.onSpeechStandby?()
        #expect(app.decision.pending)
        app.bubble.reviewShortcut?()
    case "model","modelAfterVoice":
        if source == "modelAfterVoice" { loop.onSpeech?(); loop.onSpeechStandby?() }
        #expect(app.decision.pending)
        brain.onModelStop?()
    case "modelAtZero":
        app.decision.resolve(true,source:.countdown)
        brain.onModelStop?()
    case "tab": app.bubble.reviewShortcut?()
    case "button": app.bubble.choose(false)
    case "escape": app.decision.resolve(false,source:.escape)
    case "interrupted": job.cancel()
    default: break
    }
    try await until { peer.finished == 1 }
    let result = await job.value
    let expected = switch source {
    case "escapeAtZero","escapeAfterTab": "escape"
    case "ownEscape","voice","voiceAtZero","unavailable","hidden": "countdown"
    case "voiceThenTab": "tab"
    case "modelAfterVoice","modelAtZero": "model"
    default: source
    }
    #expect((result == .approved) == (expected == "countdown" || expected == "tab"))
    #expect(loop.reviewSource == expected)
    #expect(peer.summary.contains("Robin") && peer.summary.contains("Hello"))
    #expect(peer.shown == 1)
    if ["countdown","voice","unavailable","hidden"].contains(source) { #expect(peer.ticks == [5,4,3,2,1,0]) }
    #expect(!app.decision.pending && app.bubble.reviewShortcut == nil)
}

@MainActor @Test(arguments:["not 4, it's 5","4 or 5","5 or 4","4 or four?"])
func eventAmbiguousVoiceScore(_ reply:String) {
    #expect(!AppTest.voiceAnswerMatches(reply))
}

@MainActor @Test func eventParkedRequestAfterFailure() {
    let app = Controller()
    app.renderOffscreen = true
    app.update(.open,nil)
    app.bubble.restoreDraft("Unsent question")
    app.update(.confirm,"Allow changes?")
    app.bubble.restoreDraft("y")
    app.update(.fail,"Lost connection")
    #expect(app.bubble.draft == "Unsent question")
}

@MainActor @Test func eventCountdownInstructions() throws {
    let timer = SendCountdown()
    timer.start("Publish revision")
    let hint = try #require(timer.subviews.compactMap { $0 as? NSTextField }.first)
    // Tab is offered only when macOS gave Tandem the key.
    #expect(!hint.stringValue.contains("Tab") && hint.stringValue.contains("Esc"))
    timer.tabWorks = true
    timer.tick(5)
    #expect(hint.stringValue.contains("Tab to proceed") && hint.stringValue.contains("Esc"))
    #expect(hint.intrinsicContentSize.width <= hint.frame.width)
    let cancel = try #require(timer.subviews.compactMap { $0 as? NSButton }.first)
    #expect(cancel.accessibilityLabel() == "Cancel action")
}
#endif
