#if DEBUG
import AppKit
import ClockSupport
import Testing
import TandemInput
import TandemLive
import TandemCore
@testable import TandemSession
@testable import TandemApp

@MainActor private final class OfflineDesktop: Brain, SessionLog, EventPoster {
    let (events, stream) = AsyncStream<Data>.makeStream()
    var rows = [Object]()
    var captures = 0
    var creates = 0
    func send(_ event: Object) throws { if event["type"] as? String == "response.create" { creates += 1 } }
    func close() { stream.finish() }
    func write(_ direction: String, _ event: Object) { rows.append(event) }
    func safe(_ text: String) -> String { text }
    func connect(key: String) async throws { Issue.record("Unexpected connection") }
    func post(_ event: OSEvent) throws { Issue.record("Unexpected desktop input") }
    func shot() -> LiveBrain.Snapshot {
        captures += 1
        return (Frame(id:"f_\(captures)",bounds:CGRect(x:0,y:0,width:100,height:100),
                      width:100,height:100),Data([0]),captures)
    }
}

// Exercise the actual controller's release polling, panel and session together.
// No registered shortcuts, real input, display capture, microphone or network.
@MainActor @Test func mutedTakeoverThroughController() async throws {
    _ = NSApplication.shared
    let clock = ManualClock()
    let app = Controller(clock:clock), fake = OfflineDesktop()
    app.renderOffscreen = true
    let executor = TandemInput.Executor(testSink:fake)
    let loop = Loop(executor:executor,log:fake)
    app.attach(loop,executor:executor,voice:true)
    defer { app.stop(); app.detach() }
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
        Issue.record("Unexpected action")
        return BatchResult([])
    },confirm:{ _ in false })
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    loop.onReady?()
    let task = "Numbers 1 to 20"
    try await loop.submit(task)
    loop.onAct?()
    let buttons = app.bubble.views[1].subviews.compactMap { $0 as? NSButton }
    let mic = try #require(buttons.first { $0.title == "Mute" })
    app.bubble.toggleMic()
    executor.observe(.init(kind:.keyDown,keyCode:7,time:1))
    #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
    clock.advance(.milliseconds(400))
    for _ in 0..<5000 where !clock.waiting(in:.milliseconds(100)) { await Task.yield() }
    #expect(clock.waiting(in:.milliseconds(100)))
    #expect(app.busy && loop.paused && fake.captures == 1)
    #expect(!mic.isHidden && mic.title == "Unmute")
    app.menuOpen = true
    executor.observe(.init(kind:.keyUp,keyCode:7,time:2))
    clock.advance(.milliseconds(400))
    for _ in 0..<5000 where !clock.waiting(in:.milliseconds(100)) { await Task.yield() }
    #expect(clock.waiting(in:.milliseconds(100)))
    #expect(loop.paused && fake.captures == 1)
    app.menuOpen = false
    clock.advance(.milliseconds(100))
    for _ in 0..<5000 where fake.captures < 2 { await Task.yield() }
    #expect(!loop.paused && fake.captures == 2 && loop.currentRequest == task)
    #expect(loop.microphoneMuted)
    loop.onAnswer?("Done")
    app.bubble.send("Continue")
    for _ in 0..<5000 where fake.captures < 3 { await Task.yield() }
    #expect(fake.captures == 3 && loop.microphoneMuted)
    loop.onAnswer?("Already complete")
    #expect(!mic.isHidden && mic.isEnabled && mic.title == "Unmute")
    app.bubble.toggleMic()
    #expect(!loop.microphoneMuted && mic.title == "Mute")
    app.bubble.cancel("Stopped")
    #expect(!app.busy && executor.heldCount == 0)
    let controls = fake.rows.compactMap { $0["control"] as? String }
    #expect(controls == ["inputTap","quiet","button"])
}

// Replay the first screen inspection from 76711B5A and the continuous motion
// in 92221AFC. An acknowledgement can put the panel back in Listening before
// the first tool. Movement must yield once and a new frame must carry the goal.
@MainActor @Test(arguments:[true,false]) func motionDuringFirstLookRecoversOnce(acknowledged: Bool) async throws {
    _ = NSApplication.shared
    let clock = ManualClock()
    let app = Controller(clock:clock), fake = OfflineDesktop()
    app.renderOffscreen = true
    let executor = TandemInput.Executor(testSink:fake)
    let loop = Loop(executor:executor,log:fake)
    app.attach(loop,executor:executor,voice:true)
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
        Issue.record("Unexpected desktop edit")
        return BatchResult([])
    },confirm:{ _ in false })
    brain.onAct = loop.onAct
    brain.onSpeech = loop.onSpeech
    brain.onVoiceReply = loop.onVoiceReply
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    let run = Task { try await brain.run { loop.onReady?() } }
    defer { app.stop(); fake.close(); run.cancel(); app.detach() }
    for event in [
        #"{"type":"session.started"}"#,
        #"{"type":"session.input_transcript.delta","delta":"Numbers 1 to 20"}"#,
        #"{"type":"session.output_transcript.delta","delta":"Got it"}"#,
        #"{"type":"response.output_item.done","item":{"type":"function_call","name":"look","call_id":"scan","arguments":"{}"}}"#,
        #"{"type":"response.completed"}"#
    ] {
        if !acknowledged && event.contains("session.output_transcript.delta") { continue }
        fake.stream.yield(Data(event.utf8))
    }
    for _ in 0..<5000 where !fake.rows.contains(where:{ $0["type"] as? String == "result" }) {
        await Task.yield()
    }
    let initial = fake.captures
    try #require(initial >= 2)
    executor.observe(.init(kind:.mouseMove,time:1))
    #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
    for i in 1...12 {
        clock.advance(.milliseconds(25))
        await Task.yield()
        executor.observe(.init(kind:.mouseMove,time:1 + Double(i) / 40))
    }
    #expect(loop.paused && fake.captures == initial)
    clock.advance(.milliseconds(100))
    for _ in 0..<5000 where fake.captures == initial { await Task.yield() }
    let resumes = fake.rows.filter { $0["type"] as? String == "resume" }
    #expect(resumes.count == 1 && !loop.paused)
    #expect(fake.captures == initial + 1 && brain.acts == 0)
    let frames = fake.rows.compactMap { $0["takeover"] as? Object }
    #expect(frames.first?["previous_request"] as? String == "Numbers 1 to 20")
    #expect(executor.postedCount == 0)
}
@MainActor @Test(arguments:[true,false]) func inputBurstRechecksOnce(typing: Bool) async throws {
    _ = NSApplication.shared
    let clock = ManualClock()
    let app = Controller(clock:clock), fake = OfflineDesktop()
    app.renderOffscreen = true
    let executor = TandemInput.Executor(testSink:fake)
    let loop = Loop(executor:executor,log:fake)
    app.attach(loop,executor:executor,voice:true)
    defer { app.stop(); app.detach() }
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                          execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    loop.onReady?()
    try await loop.submit("Type the next number")
    loop.onSpeech?()
    if typing { loop.onAct?() } // otherwise still thinking before first look
    for i in 1...6 {
        if typing {
            executor.observe(.init(kind:.keyDown,keyCode:7,time:Double(i)))
            executor.observe(.init(kind:.keyUp,keyCode:7,time:Double(i)+0.01))
        } else { executor.observe(.init(kind:.mouseMove,time:Double(i))) }
        try? loop.checkInput()
        #expect(loop.paused)
        clock.advance(.milliseconds(65))
        await Task.yield()
    }
    clock.advance(.milliseconds(typing ? 334 : 34))
    for _ in 0..<5000 where !clock.waiting(in:.milliseconds(1)) { await Task.yield() }
    #expect(clock.waiting(in:.milliseconds(1)))
    #expect(loop.paused && fake.captures == 1)
    clock.advance(.milliseconds(1))
    for _ in 0..<5000 where fake.captures < 2 { await Task.yield() }
    #expect(fake.captures == 2 && !loop.paused)
    #expect(fake.rows.filter { $0["type"] as? String == "resume" }.count == 1)
}

// Stop while the controller is still waiting for input to go quiet.
@MainActor @Test(arguments:["button","voice"]) func stopCancelsPendingRecheck(route: String) async throws {
    _ = NSApplication.shared
    let clock = ManualClock()
    let app = Controller(clock:clock), fake = OfflineDesktop()
    app.renderOffscreen = true
    let executor = TandemInput.Executor(testSink:fake)
    let loop = Loop(executor:executor,log:fake)
    app.attach(loop,executor:executor,voice:true)
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                          execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    let run = Task { try await brain.run {} }
    defer { app.stop(); fake.close(); run.cancel(); app.detach() }
    loop.onReady?()
    try await loop.submit("Work")
    loop.onAct?()
    executor.observe(.init(kind:.mouseMove,time:1))
    #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
    for _ in 0..<5000 where !clock.waiting(in:.milliseconds(100)) { await Task.yield() }
    try #require(clock.waiting(in:.milliseconds(100)))
    if route == "button" { app.bubble.cancel("Stopped") }
    else {
        fake.stream.yield(Data(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"stop","call_id":"halt","arguments":"{}"}}"#.utf8))
        for _ in 0..<5000 where !brain.currentRequest.isEmpty { await Task.yield() }
    }
    let frames = fake.captures
    clock.advance(.seconds(60))
    for _ in 0..<500 { await Task.yield() }
    #expect(fake.captures == frames)
    #expect(!fake.rows.contains { ["resume","silence_retry"].contains($0["type"] as? String ?? "") })
}

@MainActor @Test func clickedApprovalOnlyIgnoresMotionDuringBatch() async throws {
    _ = NSApplication.shared
    let app = Controller(), fake = OfflineDesktop()
    app.renderOffscreen = true
    let executor = TandemInput.Executor(testSink:fake)
    let loop = Loop(executor:executor,log:fake)
    app.attach(loop,executor:executor,voice:true)
    defer { app.stop(); app.detach() }
    var posts = 0
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,approved in
        guard approved else { return BatchResult([.confirm]) }
        executor.observe(.init(kind:.mouseMove,time:1))
        try loop.checkInput()
        posts += 1
        return BatchResult([.ok])
    },confirm:{ await app.confirm($0) })
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    brain.onAct = loop.onAct
    for line in [#"{"type":"session.started"}"#,
        #"{"type":"response.output_item.done","item":{"type":"function_call","name":"act","call_id":"send","arguments":"{\"frame_id\":\"f_1\",\"commands\":[{\"do\":\"click\",\"x\":10,\"y\":10}]}"}}"#] {
        fake.stream.yield(Data(line.utf8))
    }
    let run = Task { try await brain.run { loop.onReady?() } }
    defer { fake.close(); run.cancel() }
    for _ in 0..<5000 where !app.decision.pending { await Task.yield() }
    try #require(app.decision.pending)
    app.bubble.answer(true)
    for _ in 0..<5000 where !loop.paused && fake.captures < 2 { await Task.yield() }
    #expect(posts == 1 && !loop.paused && executor.generation == 0)
    #expect(!app.handle(.init(kind:.mouseMove,time:2)))
}

@MainActor @Test func secondTakeoverHasItsOwnTimeout() async throws {
    _ = NSApplication.shared
    let clock = ManualClock()
    let app = Controller(clock:clock), fake = OfflineDesktop()
    app.renderOffscreen = true
    let executor = TandemInput.Executor(testSink:fake)
    let loop = Loop(executor:executor,log:fake)
    app.attach(loop,executor:executor,voice:true)
    defer { app.stop(); app.detach() }
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                          execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    loop.onReady?()
    try await loop.submit("Keep working")
    loop.onAct?()
    executor.observe(.init(kind:.mouseMove,time:1))
    #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
    let first = try #require(app.pauseDeadline)
    clock.advance(.milliseconds(100))
    for _ in 0..<5000 where loop.paused { await Task.yield() }
    try #require(!loop.paused)
    #expect(app.pauseDeadline == nil)
    // The same work continues without a new request or answer.
    loop.onAct?()
    clock.advance(.seconds(301))
    let before = clock.now
    executor.observe(.init(kind:.mouseMove,time:302))
    #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
    let second = try #require(app.pauseDeadline)
    #expect(second > first)
    #expect(second == before.advanced(by:.seconds(300)))
    app.menuOpen = true
    clock.advance(.seconds(300))
    for _ in 0..<5000 where app.busy { await Task.yield() }
    #expect(!app.busy)
}

@MainActor @Test(arguments:["button","escape","takeover"]) func startupReleaseAndApproachNeverEndSession(path: String) async throws {
    _ = NSApplication.shared
    let app = Controller(), fake = OfflineDesktop()
    app.renderOffscreen = true
    let executor = TandemInput.Executor(testSink:fake)
    let loop = Loop(executor:executor,log:fake)
    app.attach(loop,executor:executor,voice:true)
    defer { app.stop(); app.detach() }
    for kind in [ObservedInput.Kind.keyUp,.flagsChanged,.mouseDown,.mouseDrag,.mouseUp,.mouseMove] {
        executor.observe(.init(kind:kind,keyCode:49,time:0,x:1,y:1))
    }
    try loop.checkInput()
    #expect(app.busy && !loop.paused)
    switch path {
    case "button": app.bubble.cancel("Stopped")
    case "escape":
        executor.observe(.init(kind:.keyDown,keyCode:Keys.escapeKeyCode,time:1))
        executor.observe(.init(kind:.keyDown,keyCode:Keys.escapeKeyCode,time:1.1))
    default:
        let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                              execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
        loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
        loop.onReady?()
        try await loop.submit("Write")
        loop.onAct?()
        executor.observe(.init(kind:.keyDown,keyCode:7,time:1))
        #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
        #expect(loop.paused && app.busy && executor.generation > 0)
        executor.observe(.init(kind:.keyUp,keyCode:7,time:1.1))
        return
    }
    #expect(!app.busy && executor.stopReason != nil)
    loop.onReady?()
    #expect(!app.busy)
}

@MainActor @Test func taskAndFailureCopy() throws {
    _ = NSApplication.shared
    let app = Controller()
    app.renderOffscreen = true
    func text() -> String? {
        let scroll = app.bubble.views[1].subviews.compactMap { $0 as? NSScrollView }.first
        return (scroll?.documentView as? NSTextView)?.string
    }
    app.update(.open,nil)
    app.update(.action,"  Enter\none   line\tand check  ")
    #expect(text() == "Enter one line and check")
    app.update(.ready,"Stopped by request")
    #expect(text()?.contains("next request") == true)
    app.update(.fail,nil,failure:SessionIssue.controls)
    #expect(text()?.contains("bubble") == true)
    app.update(.fail,"response.failed")
    #expect(text()?.contains("Try again") == true)
    app.update(.stop,"Input tap disabled")
    #expect(text()?.contains("Input Monitoring") == true)
    app.update(.fail,"unknown internal error 891")
    #expect(text()?.contains("891") == false)
    let failures: [(Error,String)] = [(InputFailure.monitoring,"Input Monitoring"),
        (SessionIssue.oversized,"large"),(SessionIssue.noFreshFrame,"fresh"),
        (SessionIssue.staleTimestamp,"time"),(SessionIssue.recheck,"recheck")]
    for (error,word) in failures {
        app.update(.fail,nil,failure:error)
        #expect(text()?.contains(word) == true && text()?.contains("Screen Recording") == false)
    }
    #expect(SessionNotice.failure(SessionIssue.screenPermission).contains("Screen Recording"))
    for message in ["server response says screen recording","Missing Screen Recording permission","HTTP 401 screen"] {
        let error = Failure(message)
        #expect(!SessionNotice.failure(error).contains("Screen Recording"))
        #expect(SessionNotice.failure(SessionNotice.recheckFailure(error)).contains("recheck"))
    }
    let hint = Welcome.permissionHint(ready:false)
    #expect(hint.contains("Microphone") && hint.contains("off") && hint.contains("on"))
    #expect(hint.contains("−") && hint.contains("+") && hint.contains("reopen"))
}

@MainActor @Test func bubbleRestoresUserPosition() throws {
    _ = NSApplication.shared
    let suite = UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName:suite))
    defer { preferences.removePersistentDomain(forName:suite) }
    let first = Bubble(preferences:preferences)
    let origin = try #require(NSScreen.screens.first?.visibleFrame.origin)
    let point = CGPoint(x:origin.x+130,y:origin.y+100)
    first.placeOrb(at:point,remember:true)
    let second = Bubble(preferences:preferences)
    #expect(second.views[0].window?.frame.origin == point)
}
@MainActor private final class TimingSink: EventPoster {
    var posts = [Double]()
    var first: (() -> Void)?
    func post(_ event: OSEvent) throws {
        posts.append(ProcessInfo.processInfo.systemUptime)
        if posts.count == 1 { first?() }
    }
}

// No system posts or live credentials. Include the final synthetic key-up in
// stop latency, and keep the fake-frame resume interval separate.
@MainActor @Test func localControlTimings() async throws {
    _ = NSApplication.shared
    let map = Mapping(shotW:100,shotH:100,display:DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1))
    func now() -> Double { ProcessInfo.processInfo.systemUptime }
    for kind in ["button","escape","period","mouse","keyboard"] {
        for _ in 0..<5 {
            let clock = ManualClock()
            let app = Controller(clock:clock), fake = OfflineDesktop(), sink = TimingSink()
            app.renderOffscreen = true
            let executor = TandemInput.Executor(testSink:sink,waitForInterruption:true)
            let loop = Loop(executor:executor,log:fake)
            let start = now()
            app.attach(loop,executor:executor,voice:true)
            let attached = now() - start
            defer { app.stop(); app.detach() }
            let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                                  execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
            loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
            loop.onReady?()
            try await loop.submit("Write a list")
            loop.onAct?()
            let typing = Task { try await executor.execute(.type(String(repeating:"a",count:500)),mapping:map,ticket:0) }
            defer { typing.cancel() }
            for _ in 0..<5000 where sink.posts.isEmpty { await Task.yield() }
            try #require(executor.heldCount == 1)
            let escape = ObservedInput(kind:.keyDown,keyCode:Keys.escapeKeyCode,time:1)
            var hotkey = ObservedInput(kind:.keyDown,keyCode:Keys.codes["."],time:1.1)
            hotkey.flags = Keys.flags(for:["cmd","shift"])
            let trigger = now()
            switch kind {
            case "button": app.bubble.cancel("Stopped")
            case "escape":
                executor.observe(escape)
                executor.observe(.init(kind:.keyDown,keyCode:Keys.escapeKeyCode,time:1.1))
            case "period": executor.observe(hotkey)
            case "mouse": executor.observe(.init(kind:.mouseMove,time:1))
            default:
                executor.observe(.init(kind:.keyDown,keyCode:7,time:1))
                executor.observe(.init(kind:.keyUp,keyCode:7,time:1.1))
            }
            let released = clock.now
            try? loop.checkInput()
            let count = sink.posts.count
            _ = await typing.result
            #expect(count == sink.posts.count && count == 2 && executor.heldCount == 0)
            let elapsed = try #require(sink.posts.last) - trigger
            var resume = 0.0
            if kind == "mouse" || kind == "keyboard" {
                try #require(loop.paused)
                clock.advance(.milliseconds(kind == "mouse" ? 100 : 400))
                for _ in 0..<5000 where fake.captures < 2 { await Task.yield() }
                resume = Double((clock.now - released).components.attoseconds) / 1e18
                #expect(fake.captures == 2 && !loop.paused)
            } else { #expect(!app.busy) }
            print(String(format:"LOCAL %@ attach %.4f last %.4f simulated_resume %.2f",kind,attached*1000,elapsed*1000,resume*1000))
        }
    }
}
@MainActor @Test func serviceEventToReleaseTimings() async throws {
    for kind in ["stop","speechStart"] {
        for _ in 0..<5 {
            let fake = OfflineDesktop(), sink = TimingSink()
            let executor = TandemInput.Executor(testSink:sink,waitForInterruption:true)
            let loop = Loop(executor:executor,log:fake)
            let map = Mapping(shotW:100,shotH:100,display:DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1))
            let lines = (1...500).map(String.init).joined(separator:"\n")
            var finished = false
            let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
                try await executor.execute(.type(lines),mapping:map,ticket:executor.generation)
                finished = true
                return BatchResult([.ok])
            },confirm:{ _ in false })
            loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
            let run = Task { try await brain.run {} }
            defer { loop.stop(); fake.close(); run.cancel() }
            try await loop.submit("Type 500 lines")
            var start = 0.0
            let event = kind == "stop"
                ? #"{"type":"response.output_item.done","response_id":"r","item":{"type":"function_call","name":"stop","call_id":"stop1","arguments":"{}"}}"#
                : #"{"type":"input_audio_buffer.speech_started","item_id":"new"}"#
            sink.first = {
                start = ProcessInfo.processInfo.systemUptime
                fake.stream.yield(Data(event.utf8))
            }
            fake.stream.yield(Data(#"{"type":"response.created","response":{"id":"r"}}"#.utf8))
            fake.stream.yield(Data(#"{"type":"response.output_item.done","response_id":"r","item":{"type":"function_call","name":"act","call_id":"type","arguments":"{\"frame_id\":\"f_1\",\"commands\":[{\"do\":\"type\",\"text\":\"list\"}]}"}}"#.utf8))
            for _ in 0..<5000 where !fake.rows.contains(where:{ $0["type"] as? String == "interrupted_call" }) {
                await Task.yield()
            }
            try #require(start > 0 && executor.heldCount == 0 && executor.generation > 0)
            let count = sink.posts.count
            let elapsed = try #require(sink.posts.last) - start
            #expect(!finished && count == sink.posts.count && executor.postedCharacters < lines.count)
            #expect(executor.stopReason == nil && !loop.paused)
            print(String(format:"REPLAY %@ last %.4f",kind,elapsed*1000))
        }
    }
}
@MainActor private func panelText(_ app: Controller) -> String {
    let scroll = app.bubble.views[1].subviews.compactMap { $0 as? NSScrollView }.first
    return (scroll?.documentView as? NSTextView)?.string ?? ""
}

@MainActor @Test(arguments:[true,false]) func revealRoutesTypingToPanel(paused: Bool) async throws {
    _ = NSApplication.shared
    let app = Controller(), fake = OfflineDesktop()
    app.renderOffscreen = true
    let executor = TandemInput.Executor(testSink:fake)
    let loop = Loop(executor:executor,log:fake)
    app.attach(loop,executor:executor,voice:true)
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    loop.onReady?()
    defer { app.stop(); app.detach(); app.bubble.views.forEach { $0.window?.orderOut(nil) } }
    if paused {
        try await loop.submit("Keep working")
        loop.onAct?()
        executor.observe(.init(kind:.mouseMove,time:1))
        try? loop.checkInput()
        try #require(loop.paused)
    }
    let content = app.bubble.views[1]
    let minimize = try #require(content.subviews.compactMap { $0 as? NSButton }.first { $0.title == "×" })
    minimize.performClick(nil)
    try #require(app.bubble.minimized)
    if paused { app.bubble.start() } else { app.open(control:.shortcut) }
    #expect(app.busy && !loop.paused && !app.bubble.minimized)
    let panel = try #require(content.window as? Panel)
    try #require(panel.acceptsText && panel.canBecomeKey)
    let field = try #require(content.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
    let editor = try #require(field.currentEditor() as? NSTextView)
    try #require(panel.firstResponder === editor)
    let key = try #require(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:1,
        windowNumber:panel.windowNumber,context:nil,characters:"x",charactersIgnoringModifiers:"x",isARepeat:false,keyCode:7))
    panel.sendEvent(key)
    #expect(editor.string == "x")
    #expect(executor.postedCount == 0)
}

@MainActor @Test func updateCannotTerminateActiveWork() throws {
    _ = NSApplication.shared
    let app = App()
    let c = app.controller
    c.renderOffscreen = true
    defer { c.bubble.views.forEach { $0.window?.orderOut(nil) } }
    #expect(app.canQuitForInstallation())
    c.update(.open,nil)
    c.update(.confirm,"Approve Send?")
    let panel = try #require(c.bubble.views[1].window as? Panel)
    let minimize = try #require(c.bubble.views[1].subviews.compactMap { $0 as? NSButton }.first { $0.title == "×" })
    minimize.performClick(nil)
    #expect(!app.canQuitForInstallation())
    #expect(c.busy && panelText(c) == "Approve Send?")
    #expect(!panel.isVisible && !panel.isKeyWindow && c.bubble.minimized)
    #expect(c.bubble.views[0].toolTip?.contains("session ends") == true)
    c.update(.pause,"Paused")
    #expect(!app.canQuitForInstallation())
    c.update(.stop,"Stopped")
    #expect(app.canQuitForInstallation())
    c.update(.open,nil)
    c.detach()
    #expect(app.canQuitForInstallation())
}

@MainActor @Test(arguments:["transcript","marker","response.completed","response.cancelled","response.failed","response.incomplete"])
func speechInterruptReturnsToStandby(path: String) async throws {
    let withTranscript = path == "transcript"
    _ = NSApplication.shared
    let clock = ManualClock()
    let app = Controller(clock:clock), fake = OfflineDesktop()
    app.renderOffscreen = true
    let executor = TandemInput.Executor(testSink:fake)
    let loop = Loop(executor:executor,log:fake)
    app.attach(loop,executor:executor,voice:true)
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
        fake.stream.yield(Data(#"{"type":"input_audio_buffer.speech_started","item_id":"new"}"#.utf8))
        if withTranscript { fake.stream.yield(Data(#"{"type":"session.input_transcript.delta","delta":"hold on"}"#.utf8)) }
        while !Task.isCancelled { await Task.yield() }
        return BatchResult([.ok])
    },confirm:{ _ in false })
    brain.onAct = loop.onAct
    brain.onSpeech = loop.onSpeech
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    let run = Task { try await brain.run {} }
    defer { app.stop(); app.detach(); fake.close(); run.cancel() }
    loop.onReady?()
    try await loop.submit("Write numbers")
    fake.stream.yield(Data(#"{"type":"response.created","response":{"id":"original"}}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"act","call_id":"turn","arguments":"{\"frame_id\":\"f_1\",\"commands\":[{\"do\":\"type\",\"text\":\"a\"}]}"}}"#.utf8))
    for _ in 0..<5000 where executor.generation == 0 || (withTranscript && fake.captures < 2) {
        await Task.yield()
    }
    #expect(executor.generation > 0 && executor.heldCount == 0)
    #expect(app.busy && !loop.paused)
    if withTranscript {
        #expect(panelText(app).contains("Working on your request"))
    } else {
        #expect(panelText(app).contains("standby") == loop.onStandby)
    }
    if path.hasPrefix("response.") {
        // No transcript followed the interruption. A service response can
        // still start and end while the consumer waits for the next turn.
        fake.stream.yield(Data(#"{"type":"session.delegation.created","delegation":{"response_id":"next"}}"#.utf8))
        fake.stream.yield(Data(#"{"type":"response.created","response":{"id":"next"}}"#.utf8))
        fake.stream.yield(Data(#"{"type":"\#(path)","response":{"id":"next","usage":{}}}"#.utf8))
        for _ in 0..<5000 where !fake.rows.contains(where:{ $0["type"] as? String == path }) { await Task.yield() }
        #expect(fake.rows.contains(where:{ $0["type"] as? String == path }))
    }
    #expect(!loop.responseInFlight)
    clock.advance(.seconds(60))
    for _ in 0..<5000 where !loop.onStandby { await Task.yield() }
    #expect(loop.onStandby && panelText(app).contains("standby"))
    app.bubble.send("Next request")
    for _ in 0..<5000 where loop.currentRequest != "Next request" { await Task.yield() }
    #expect(loop.currentRequest == "Next request" && !loop.onStandby)
}
@MainActor @Test(arguments:["response.cancelled","response.failed","response.incomplete"])
func terminalFailureEndsResponseActivity(path: String) async throws {
    let fake = OfflineDesktop()
    let executor = TandemInput.Executor(testSink:fake)
    let loop = Loop(executor:executor,log:fake)
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                          execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    var activity = [Bool]()
    loop.onResponseActivity = { activity.append($0) }
    fake.stream.yield(Data(#"{"type":"response.created","response":{"id":"r"}}"#.utf8))
    fake.stream.yield(Data(#"{"type":"\#(path)","response":{"id":"r"}}"#.utf8))
    fake.close()
    do { _ = try await brain.run {}; Issue.record("Expected terminal failure") }
    catch { #expect(String(describing:error) == path) }
    #expect(activity == [true,false])
    #expect(!loop.responseInFlight)
}
@MainActor @Test func offlineReviewUsesMemoryAndQueuesOneRecording() throws {
    _ = NSApplication.shared
    let c = Controller(), fake = OfflineDesktop()
    let loop = Loop(executor:TandemInput.Executor(testSink:fake),log:fake)
    let sample = UUID().uuidString
    try AppTest.prepareReview(c,key:sample,recording:([1,2],[3,4]))
    #expect(c.credentials.usingTemporary)
    #expect(try c.credentials.current() == sample)
    guard case .wav(let pcm) = c.reviewRequest?(loop) else { Issue.record("Missing recording"); return }
    #expect(pcm == [1,2])
    var received = [[Int16]]()
    for posted in [0,46,47,48,100] { loop.sendRecording(after:posted) { received.append($0) } }
    #expect(received == [[3,4]])
    #expect(fake.rows.first?["posted_characters"] as? Int == 47)
    #expect(throws:Failure.self) { try loop.beforeAct?(Act(frameID:"f",commands:[.openApp("Other")])) }
    c.credentials.forget()
}

@MainActor @Test(arguments:[0,SIGTERM,SIGINT]) func systemTerminationReleasesHeldInput(signal: Int32) async throws {
    _ = NSApplication.shared
    let app = App(), c = app.controller, sink = TimingSink()
    c.renderOffscreen = true
    let executor = TandemInput.Executor(testSink:sink,waitForInterruption:true)
    let loop = Loop(executor:executor,log:OfflineDesktop())
    c.attach(loop,executor:executor,voice:true)
    let map = Mapping(shotW:100,shotH:100,display:DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1))
    let work = Task { try await executor.execute(.type("abc"),mapping:map,ticket:0) }
    defer { work.cancel(); c.stop(); c.detach() }
    for _ in 0..<5000 where sink.posts.isEmpty { await Task.yield() }
    try #require(executor.heldCount == 1)
    if signal == 0 {
        #expect(app.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
    } else {
        var callbacks = [Int32: @MainActor () -> Void]()
        var exited = false
        app.handleTerminationSignals(register:{ callbacks[$0] = $1 },exit:{
            #expect(!c.busy && executor.heldCount == 0 && sink.posts.count == 2)
            exited = true
        })
        let handler = try #require(callbacks[signal])
        handler()
        #expect(exited)
    }
    #expect(!c.busy && executor.heldCount == 0 && executor.stopReason != nil)
    #expect(sink.posts.count == 2)
}

@MainActor @Test func revealWhilePostingNeverTargetsComposer() async throws {
    _ = NSApplication.shared
    let c = Controller(), sink = TimingSink()
    let executor = TandemInput.Executor(testSink:sink)
    let loop = Loop(executor:executor,log:OfflineDesktop())
    c.renderOffscreen = true
    c.attach(loop,executor:executor,voice:false)
    defer { c.stop(); c.detach(); c.bubble.views.forEach { $0.window?.orderOut(nil) } }
    loop.onReady?()
    loop.onAct?()
    let view = c.bubble.views[1]
    let panel = try #require(view.window as? Panel)
    let field = try #require(view.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
    let hide = try #require(view.subviews.compactMap { $0 as? NSButton }.first { $0.title == "×" })
    hide.performClick(nil)
    sink.first = { c.bubble.start() }
    let map = Mapping(shotW:100,shotH:100,display:DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1))
    try await executor.execute(.type("abc"),mapping:map,ticket:0)
    #expect(sink.posts.count == 6 && !c.bubble.minimized)
    #expect(!panel.acceptsText && !panel.canBecomeKey && !field.isEnabled)
    #expect(field.currentEditor() == nil)
    #expect(!field.acceptsFirstMouse(for:nil))
    loop.onAnswer?("Done")
    #expect(field.isEnabled)
}

@MainActor @Test func disabledTapIsNotAccessibility() {
    for message in [SessionNotice.stop("Input tap disabled"), SessionNotice.failure(InputFailure.tap)] {
        #expect(message.contains("Input Monitoring") && !message.contains("Accessibility"))
        #expect(message.contains("reopen"))
    }
    let message = SessionNotice.failure(SessionIssue.captureStart)
    #expect(message.contains("Screen Recording") && message.contains("−") && message.contains("+"))
}

@MainActor @Test func unavailableSessionShowsRecovery() async {
    let fake = OfflineDesktop()
    let loop = Loop(executor:TandemInput.Executor(testSink:fake),log:fake)
    do { try await loop.submit("test"); Issue.record("Expected unavailable session") }
    catch {
        #expect(error is SessionIssue)
        #expect(SessionNotice.failure(error).contains("Start a new session"))
    }
}

@Test func audioNoticesDescribeRecovery() {
    #expect(SessionNotice.failure(SessionIssue.audioStart).contains("audio"))
    #expect(SessionNotice.failure(SessionIssue.speakerStart).contains("sound output"))
}
@MainActor @Test func installerNoticeKeepsVisiblePromptAndPhaseIcon() throws {
    _ = NSApplication.shared
    let app = App(), bubble = app.controller.bubble
    app.controller.renderOffscreen = true
    defer { bubble.views.forEach { $0.window?.orderOut(nil) } }
    app.controller.update(.open,nil)
    app.controller.update(.confirm,"Approve Send?")
    bubble.show()
    let panel = try #require(bubble.views[1].window)
    let icon = try #require(bubble.views[0].subviews.first)
    let key = panel.isKeyWindow
    for _ in 0..<2 { #expect(!app.canQuitForInstallation()) }
    #expect(panel.isVisible && panel.isKeyWindow == key)
    #expect(icon.superview === bubble.views[0])
    let text = panelText(app.controller)
    #expect(text.contains("Approve Send?"))
    #expect(text.components(separatedBy:"Updates can proceed after the session ends.").count == 2)
}

@MainActor @Test(arguments:["act","look","response","delegation","late"])
func videoStaysOnDuringWork(path: String) async throws {
    _ = NSApplication.shared
    let clock = ManualClock(), fake = OfflineDesktop()
    let app = Controller(clock:clock)
    app.renderOffscreen = true
    let executor = TandemInput.Executor(testSink:fake)
    let loop = Loop(executor:executor,log:fake)
    app.attach(loop,executor:executor,voice:true)
    var videoDuringTool: Bool?
    let brain = LiveBrain(transport:fake,log:fake,capture:{
        if fake.captures > 0 { videoDuringTool = !loop.onStandby }
        return fake.shot()
    },execute:{ _,_ in
        #expect(!loop.onStandby)
        return BatchResult([.ok])
    },confirm:{ _ in false })
    brain.onSpeech = loop.onSpeech
    brain.onAct = loop.onAct
    brain.onAnswer = loop.onAnswer
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    let run = Task { try await brain.run { loop.onReady?() } }
    defer { app.stop(); app.detach(); fake.close(); run.cancel() }
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    emit(#"{"type":"session.started"}"#)
    emit(#"{"type":"session.input_transcript.delta","delta":"Work"}"#)
    if path == "response" { emit(#"{"type":"response.created","response":{"id":"r"}}"#) }
    if path == "delegation" { emit(#"{"type":"session.delegation.created","delegation":{"response_id":"r"}}"#) }
    emit(#"{"type":"test.read"}"#)
    for _ in 0..<5000 where !fake.rows.contains(where:{ $0["type"] as? String == "test.read" }) || !fake.rows.contains(where:{ $0["delta"] as? String == "Work" }) {
        await Task.yield()
    }
    clock.advance(.seconds(61))
    for _ in 0..<5000 where !loop.onStandby && !loop.responseInFlight { await Task.yield() }
    if path == "response" || path == "delegation" {
        #expect(loop.responseInFlight && !loop.onStandby && !panelText(app).contains("standby"))
    } else {
        #expect(loop.onStandby)
    }
    if path == "late" {
        emit(#"{"type":"response.created","response":{"id":"late"}}"#)
        for _ in 0..<5000 where !loop.responseInFlight { await Task.yield() }
        #expect(!loop.onStandby && !panelText(app).contains("standby"))
        emit(#"{"type":"response.completed","response":{"id":"late"}}"#)
        for _ in 0..<5000 where loop.responseInFlight { await Task.yield() }
        clock.advance(.seconds(60))
        for _ in 0..<5000 where !loop.onStandby { await Task.yield() }
        #expect(loop.onStandby && panelText(app).contains("standby"))
        emit(#"{"type":"response.in_progress","response":{"id":"late"}}"#)
        emit(#"{"type":"test.drained"}"#)
        for _ in 0..<5000 where !fake.rows.contains(where:{ $0["type"] as? String == "test.drained" }) { await Task.yield() }
        #expect(fake.rows.contains(where:{ $0["type"] as? String == "test.drained" }))
        #expect(loop.onStandby && !loop.responseInFlight)
        return
    }
    if path == "look" {
        emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"look","call_id":"scan","arguments":"{}"}}"#)
    } else {
        emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"act","call_id":"a","arguments":"{\"frame_id\":\"f_1\",\"commands\":[{\"do\":\"type\",\"text\":\"a\"}]}"}}"#)
    }
    for _ in 0..<5000 where videoDuringTool == nil { await Task.yield() }
    #expect(videoDuringTool == true && !loop.onStandby)
}

// Controller, session and event reader together, stopped inside the two
// seconds between the user's words and the recovery request.
@MainActor private final class SpeechDesk {
    let clock = ManualClock(), fake = OfflineDesktop()
    let app: Controller, executor: TandemInput.Executor, loop: Loop, brain: LiveBrain
    var acts = 0
    private var run: Task<String,Error>?

    init() {
        _ = NSApplication.shared
        let clock = clock, fake = fake
        app = Controller(clock:clock)
        app.renderOffscreen = true
        executor = TandemInput.Executor(testSink:fake)
        loop = Loop(executor:executor,log:fake)
        app.attach(loop,executor:executor,voice:true)
        var count: () -> Int = { 0 }
        brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
            if count() == 1 { try await clock.sleep(until:clock.now + .seconds(500)) }
            return BatchResult([.ok])
        },confirm:{ _ in false })
        count = { [unowned self] in acts += 1; return acts }
        brain.clock = clock
        brain.onAct = loop.onAct
        brain.onSpeech = loop.onSpeech
        brain.onVoiceReply = loop.onVoiceReply
        brain.onAnswer = loop.onAnswer
        loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    }
    var creates: Int { fake.creates }
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    func act(_ id: String) {
        emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"act","call_id":"\#(id)","arguments":"{\"frame_id\":\"f_\#(fake.captures)\",\"commands\":[{\"do\":\"type\",\"text\":\"a\"}]}"}}"#)
    }
    func until(_ done: () -> Bool) async { for _ in 0..<5000 where !done() { await Task.yield() } }
    func drain() async { for _ in 0..<500 { await Task.yield() } }
    func speak(_ words: String) async throws {
        run = Task { [brain] in try await brain.run {} }
        loop.onReady?()
        try await loop.submit("Type 1 to 500")
        emit(#"{"type":"response.created","response":{"id":"old"}}"#)
        act("one")
        await until { acts == 1 }
        emit(#"{"type":"session.input_transcript.delta","delta":"\#(words)"}"#)
        await until { fake.captures == 2 }
        await drain()
        try #require(acts == 1 && fake.captures == 2 && creates == 1)
    }
    func finish() { app.stop(); fake.close(); run?.cancel(); app.detach() }
}

@MainActor @Test(arguments:["button","menu","escape","globalShortcut","panelShortcut","mute"])
func localControlCancelsSpeechRecovery(route: String) async throws {
    let desk = SpeechDesk()
    defer { desk.finish() }
    try await desk.speak("Use bold")
    switch route {
    case "button": desk.app.bubble.cancel("Stopped")
    case "menu": desk.app.stop(control:.menu)
    case "escape":
        for time in [2.0,2.1] { _ = desk.app.handle(.init(kind:.keyDown,keyCode:53,time:time)) }
    case "globalShortcut": desk.app.shortcut.stop()
    case "panelShortcut": desk.app.bubble.cancel(PanelKeys.periodStop)
    default: desk.app.bubble.toggleMic()
    }
    desk.clock.advance(.seconds(2))
    await desk.drain()
    #expect(desk.creates == 1 && desk.acts == 1)
    #expect(!desk.fake.rows.contains { $0["state"] as? String == "sent" })
    #expect(desk.app.busy == (route == "mute"))
    if route == "mute" {
        #expect(desk.loop.microphoneMuted)
        #expect(panelText(desk.app).contains("You spoke, so I paused"))
        desk.clock.advance(.seconds(60))
        await desk.until { desk.loop.onStandby }
        #expect(desk.loop.onStandby)
    }
}

// Every way a recovery can end leaves Thinking for a state the user can act in.
@MainActor @Test(arguments:["text","empty","unanswered"]) func spokenRecoveryNeverStaysThinking(path: String) async throws {
    let desk = SpeechDesk()
    defer { desk.finish() }
    try await desk.speak("Stop")
    #expect(panelText(desk.app).contains("Working on your request"))
    desk.emit(#"{"type":"session.output_transcript.delta","delta":"Okay"}"#)
    await desk.until { panelText(desk.app) == "Okay" }
    desk.clock.advance(.seconds(2))
    await desk.until { desk.creates == 2 }
    await desk.drain()
    #expect(desk.creates == 2 && desk.loop.responseInFlight)
    #expect(panelText(desk.app).contains("Working on your request"))
    if path == "unanswered" {
        for _ in 0..<2 { desk.clock.advance(.seconds(20)); await desk.drain() }
        #expect(desk.creates == 3)
    } else {
        desk.emit(#"{"type":"response.created","response":{"id":"new"}}"#)
        if path == "text" { desk.emit(#"{"type":"response.output_text.done","text":"Stopped there."}"#) }
        desk.emit(#"{"type":"response.completed","response":{"id":"new"}}"#)
        await desk.drain()
        if path == "text" { #expect(panelText(desk.app) == "Stopped there.") }
    }
    #expect(!desk.loop.responseInFlight)
    desk.clock.advance(.seconds(60))
    await desk.until { desk.loop.onStandby }
    #expect(desk.loop.onStandby && desk.app.busy && desk.acts == 1)
}

// A spoken acknowledgement shows Listening, but the words are still unanswered.
@MainActor @Test(arguments:[false,true]) func inputDuringSpeechWindowRechecksOnce(acknowledged: Bool) async throws {
    let desk = SpeechDesk()
    defer { desk.finish() }
    try await desk.speak("Use bold")
    if acknowledged {
        desk.emit(#"{"type":"session.output_transcript.delta","delta":"Okay"}"#)
        await desk.until { panelText(desk.app) == "Okay" }
    }
    desk.executor.observe(.init(kind:.keyDown,keyCode:7,time:1))
    desk.executor.observe(.init(kind:.keyUp,keyCode:7,time:1.1))
    #expect(throws:InputFailure.interrupted) { try desk.loop.checkInput() }
    await desk.until { desk.clock.waiting(in:.milliseconds(400)) }
    desk.clock.advance(.milliseconds(400))
    await desk.until { desk.creates == 2 }
    await desk.drain()
    desk.clock.advance(.seconds(3))
    await desk.drain()
    #expect(desk.creates == 2 && !desk.loop.paused)
    let note = try #require(desk.fake.rows.compactMap { $0["takeover"] as? Object }.last)
    #expect(note["current_request"] as? String == "Use bold")
    desk.emit(#"{"type":"response.created","response":{"id":"fresh"}}"#)
    desk.act("two")
    await desk.until { desk.acts == 2 }
    await desk.drain()
    #expect(desk.acts == 2)
}

@MainActor @Test func draftSurvivesGoWhileThinking() async throws {
    let desk = SpeechDesk()
    defer { desk.finish() }
    try await desk.speak("Use bold")
    let field = try #require(desk.app.bubble.views[1].subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
    desk.app.bubble.enter("Also underline it")
    await desk.drain()
    #expect(field.stringValue == "Also underline it")
    #expect(desk.loop.currentRequest == "Type 1 to 500 Use bold")
    desk.emit(#"{"type":"session.output_transcript.delta","delta":"Okay"}"#)
    await desk.until { panelText(desk.app) == "Okay" }
    #expect(field.stringValue == "Also underline it")
    desk.app.bubble.enter(field.stringValue)
    await desk.until { desk.loop.currentRequest == "Also underline it" }
    #expect(desk.loop.currentRequest == "Also underline it" && field.stringValue.isEmpty)
    // The typed request replaces the pending speech.
    await desk.until { desk.creates == 2 }
    desk.clock.advance(.seconds(3))
    await desk.drain()
    #expect(desk.creates == 2)
}

@MainActor @Test func offlineReviewAllowsOnlyInertCommands() throws {
    _ = NSApplication.shared
    let c = Controller(), fake = OfflineDesktop()
    let loop = Loop(executor:TandemInput.Executor(testSink:fake),log:fake)
    try AppTest.prepareReview(c,key:UUID().uuidString,recording:([1],[2]))
    defer { c.credentials.forget() }
    _ = c.reviewRequest?(loop)
    let check = try #require(loop.beforeAct)
    func chord(_ text: String) throws -> Command { .key(try #require(Keys.parseCombo(text))) }
    for text in ["pageup","PgDn","home","end","up","down","left","right","cmd+up","command+down","cmd+left","cmd+right"] {
        #expect(throws:Never.self) { try check(Act(frameID:"f",commands:[try chord(text)])) }
    }
    #expect(throws:Never.self) { try check(Act(frameID:"f",commands:[.wait(100),.type("1\n2\n"),.wait(5)])) }
    for text in ["return","delete","forwarddelete","tab","space","escape","a","1","cmd+a","cmd+f","cmd+z","cmd+v","cmd+return",
                 "cmd+delete","cmd+home","rightcmd+up","ctrl+up","option+left","shift+down","cmd+shift+up","fn+left"] {
        #expect(throws:Failure.self) { try check(Act(frameID:"f",commands:[try chord(text)])) }
    }
    for command: Command? in [nil,.type("12a"),.click(x:1,y:1,button:.left,count:1),.scroll(x:1,y:1,dx:0,dy:40),.openApp("TextEdit"),.key([])] {
        #expect(throws:Failure.self) { try check(Act(frameID:"f",commands:[.type("1"),command])) }
    }
}
#endif
