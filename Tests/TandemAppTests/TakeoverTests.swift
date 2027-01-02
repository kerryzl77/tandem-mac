#if DEBUG
import AppKit
import ClockSupport
import Testing
import TandemMemory
import TandemInput
import TandemLive
import TandemCore
@testable import TandemSession
@testable import TandemApp

@MainActor @Test func sessionBillingNoticeDistinguishesExhaustionFromThrottling() throws {
    let message = "You have no credits remaining. Add credits to continue using the API at https://platform.openai.com/settings/organization/billing/."
    for detail: Object in [["message":message], ["code":"insufficient_quota"], ["type":"insufficient_quota"]] {
        let issue = try #require(TandemLive.Session.httpIssue(status:429, error:detail))
        let notice = SessionNotice.failure(issue)
        #expect(notice.contains("billing"))
        #expect(!notice.contains("https://"))
        #expect(TandemLive.Session.httpIssue(status:401, error:detail) == .credential)
        #expect(TandemLive.Session.httpIssue(status:500, error:detail) == nil)
    }
    #expect(TandemLive.Session.httpIssue(status:429, error:["code":"rate_limit_exceeded"]) == .limited)
    #expect(TandemLive.Session.httpIssue(status:429, error:nil) == .limited)
}

@MainActor private final class OfflineDesktop: Brain, SessionLog, EventPoster {
    // Historical packet replay.
    var legacyActions = true
    let (events, stream) = AsyncStream<Data>.makeStream()
    var rows = [Object]()
    var captures = 0
    var creates = 0
    var sent = [Object]()
    var refusesCreate = false
    func send(_ event: Object) throws {
        if refusesCreate, event["type"] as? String == "response.create" { throw Failure("Data channel send failed") }
        sent.append(event)
        if event["type"] as? String == "response.create" { creates += 1 }
    }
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
    let app = Controller(clock:clock,quiet:.earlier), fake = OfflineDesktop()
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
    loop.onAnswer?("")
    let details = app.bubble.views[1].subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }
    #expect(details.contains { $0.string == "Already complete" })
    #expect(!mic.isHidden && mic.isEnabled && mic.title == "Unmute")
    app.bubble.toggleMic()
    #expect(!loop.microphoneMuted && mic.title == "Mute")
    app.bubble.cancel("Stopped")
    #expect(!app.busy && executor.heldCount == 0)
    let controls = fake.rows.compactMap { $0["control"] as? String }
    #expect(controls == ["inputTap","quiet","button"])
}

// Replay the first screen inspection and the continuous motion
// in a later trial. An acknowledgement can put the panel back in Listening before
// the first tool. Movement must yield once and a new frame must carry the goal.
@MainActor @Test(arguments:[true,false]) func motionDuringFirstLookRecoversOnce(acknowledged: Bool) async throws {
    _ = NSApplication.shared
    let clock = ManualClock()
    let app = Controller(clock:clock,quiet:.earlier), fake = OfflineDesktop()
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
    let app = Controller(clock:clock,quiet:.earlier), fake = OfflineDesktop()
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

// Stop while the controller is still waiting for input to go quiet. The button ends the work. The
// model's own stop ends input only: the one recheck after the user's hand still comes.
@MainActor @Test(arguments:["button","voice"]) func stopCancelsPendingRecheck(route: String) async throws {
    _ = NSApplication.shared
    let clock = ManualClock()
    let app = Controller(clock:clock,quiet:.earlier), fake = OfflineDesktop()
    app.renderOffscreen = true
    let executor = TandemInput.Executor(testSink:fake)
    let loop = Loop(executor:executor,log:fake)
    app.attach(loop,executor:executor,voice:true)
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                          execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    brain.clock = clock     // Without it the retry after 20 seconds of silence runs on real time.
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
        for _ in 0..<5000 where !fake.rows.contains(where:{ $0["type"] as? String == "model_stop" }) { await Task.yield() }
    }
    let frames = fake.captures
    clock.advance(route == "button" ? .seconds(60) : .seconds(1))     // The recheck comes well before that retry.
    for _ in 0..<500 { await Task.yield() }
    let resumes = fake.rows.filter { ["resume","silence_retry"].contains($0["type"] as? String ?? "") }.count
    #expect(fake.captures == frames + (route == "voice" ? 1 : 0) && resumes == (route == "voice" ? 1 : 0),"\(fake.captures - frames) \(resumes)")
    #expect(executor.postedCount == 0 && executor.heldCount == 0)
}

// The hand that clicked Yes still moves. A click, a scroll or a key is a takeover.
@MainActor @Test(arguments:[ObservedInput.Kind.mouseMove,.mouseDown,.scroll,.keyDown])
func clickedApprovalOnlyIgnoresMotionDuringBatch(kind: ObservedInput.Kind) async throws {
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
        executor.observe(.init(kind:kind,keyCode:kind == .keyDown ? 0 : nil,time:1))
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
    let moved = kind == .mouseMove
    #expect(posts == (moved ? 1 : 0) && loop.paused == !moved && (executor.generation == 0) == moved)
    if moved { #expect(!app.handle(.init(kind:.mouseMove,time:2))) }
}

@MainActor @Test func secondTakeoverHasItsOwnTimeout() async throws {
    _ = NSApplication.shared
    let clock = ManualClock()
    let app = Controller(clock:clock,quiet:.earlier), fake = OfflineDesktop()
    app.renderOffscreen = true
    app.limits = .timed   // The limits are optional now. This test covers them.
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
            let app = Controller(clock:clock,quiet:.earlier), fake = OfflineDesktop(), sink = TimingSink()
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
            let executor = TandemInput.Executor(testSink:sink,waitForInterruption:kind == "stop")
            let loop = Loop(executor:executor,log:fake)
            let map = Mapping(shotW:100,shotH:100,display:DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1))
            let lines = (1...(kind == "stop" ? 500 : 12)).map(String.init).joined(separator:"\n")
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
            if kind == "speechStart" {
                // A sound ends nothing. Every line is typed.
                for _ in 0..<4000 where !finished { try await Task.sleep(for:.milliseconds(5)) }
                #expect(start > 0 && finished && executor.heldCount == 0 && executor.postedCharacters == lines.count)
                continue
            }
            for _ in 0..<5000 where executor.generation == 0 || executor.heldCount > 0 { await Task.yield() }
            for _ in 0..<200 { await Task.yield() }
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
    // × now ends the session, so the composer is never hidden while one is open.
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
    #expect(!app.canQuitForInstallation())
    #expect(c.busy && panelText(c) == "Approve Send?")
    #expect(c.bubble.views[0].toolTip?.contains("session ends") == true)
    // × during an approval ends the session and hides the composer. Nothing was approved.
    let close = try #require(c.bubble.views[1].subviews.compactMap { $0 as? NSButton }.first { $0.title == "×" })
    c.bubble.hover(true)
    close.performClick(nil)
    #expect(!c.busy && !panel.isVisible && !panel.isKeyWindow && c.bubble.minimized)
    #expect(app.canQuitForInstallation())
    c.update(.open,nil)
    c.update(.confirm,"Approve Send?")
    #expect(c.busy && !c.bubble.minimized)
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
    // Words or a sound end nothing. The action finishes, its turn is answered, and the session returns to standby.
    var running = true, finished = false
    let withTranscript = path == "transcript"
    _ = NSApplication.shared
    let clock = ManualClock()
    let app = Controller(clock:clock,quiet:.earlier), fake = OfflineDesktop()
    app.renderOffscreen = true
    app.limits = .timed   // The limits are optional now. This test covers them.
    let executor = TandemInput.Executor(testSink:fake)
    let loop = Loop(executor:executor,log:fake)
    app.attach(loop,executor:executor,voice:true)
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
        fake.stream.yield(Data(#"{"type":"input_audio_buffer.speech_started","item_id":"new"}"#.utf8))
        if withTranscript { fake.stream.yield(Data(#"{"type":"session.input_transcript.delta","delta":"hold on"}"#.utf8)) }
        while running { try Task.checkCancellation(); await Task.yield() }
        finished = true
        return BatchResult([.ok])
    },confirm:{ _ in false })
    brain.onAct = loop.onAct
    brain.onSpeech = loop.onSpeech
    brain.onAnswer = loop.onAnswer
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    let run = Task { try await brain.run {} }
    defer { app.stop(); app.detach(); fake.close(); run.cancel() }
    loop.onReady?()
    try await loop.submit("Write numbers")
    fake.stream.yield(Data(#"{"type":"response.created","response":{"id":"original"}}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"act","call_id":"turn","arguments":"{\"frame_id\":\"f_1\",\"commands\":[{\"do\":\"type\",\"text\":\"a\"}]}"}}"#.utf8))
    for _ in 0..<5000 where !fake.rows.contains(where:{ ($0["type"] as? String)?.contains(withTranscript ? "transcript" : "speech_started") == true }) {
        await Task.yield()
    }
    for _ in 0..<500 { await Task.yield() }
    #expect(executor.generation == 0 && fake.captures == 1 && !finished)
    #expect(app.busy && !loop.paused && !loop.onStandby && !panelText(app).contains("standby"))
    if path.hasPrefix("response.") {
        // No transcript followed the sound. A service response can still start and end over the action.
        fake.stream.yield(Data(#"{"type":"session.delegation.created","delegation":{"response_id":"next"}}"#.utf8))
        fake.stream.yield(Data(#"{"type":"response.created","response":{"id":"next"}}"#.utf8))
        fake.stream.yield(Data(#"{"type":"\#(path)","response":{"id":"next","usage":{}}}"#.utf8))
        for _ in 0..<5000 where !fake.rows.contains(where:{ $0["type"] as? String == path }) { await Task.yield() }
        #expect(fake.rows.contains(where:{ $0["type"] as? String == path }))
    }
    running = false
    for _ in 0..<5000 where fake.creates < 2 { await Task.yield() }
    #expect(finished && fake.creates == 2 && executor.generation == 0)
    #expect(fake.sent.filter { String(describing:$0).contains("hold on") }.count == (withTranscript ? 1 : 0))
    fake.stream.yield(Data(#"{"type":"response.created","response":{"id":"done"}}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.output_text.done","response_id":"done","text":"Written."}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.completed","response":{"id":"done"}}"#.utf8))
    for _ in 0..<500 { await Task.yield() }
    #expect(!loop.responseInFlight)
    clock.advance(.seconds(60))
    for _ in 0..<5000 where !loop.onStandby { await Task.yield() }
    #expect(loop.onStandby && panelText(app) == "Written.")       // The answer stays readable.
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
    sink.first = { c.bubble.start() }
    let map = Mapping(shotW:100,shotH:100,display:DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1))
    try await executor.execute(.type("abc"),mapping:map,ticket:0)
    #expect(sink.posts.count == 6 && !c.bubble.minimized)
    // The field stays usable for typed steering, yet a reveal never gives it the keys.
    #expect(!panel.acceptsText && !panel.canBecomeKey && field.isEnabled)
    #expect(field.currentEditor() == nil)
    // A click into the field during the action takes control before any focus change.
    let spot = panel.convertPoint(toScreen:field.convert(CGPoint(x:field.bounds.midX,y:field.bounds.midY),to:nil))
    let quartz = Displays.toAppKit(spot)   // The flip is its own inverse.
    if panel.isVisible {
        #expect(c.bubble.fieldInput(.init(kind:.mouseDown,time:1,x:quartz.x,y:quartz.y)))
        #expect(!c.handle(.init(kind:.mouseDown,time:1,x:quartz.x,y:quartz.y)))
    }
    #expect(!c.bubble.fieldInput(.init(kind:.mouseDown,time:1,x:quartz.x + 4000,y:quartz.y)))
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
    let app = Controller(clock:clock,quiet:.earlier)
    app.renderOffscreen = true
    app.limits = .timed   // The limits are optional now. This test covers them.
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
    brain.clock = ManualClock()     // The retry after 20 seconds of silence must not run on real time.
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

// Controller, session and event reader together. The user speaks while the first action runs.
@MainActor private final class SpeechDesk {
    let clock = ManualClock(), fake = OfflineDesktop()
    let app: Controller, executor: TandemInput.Executor, loop: Loop, brain: LiveBrain
    var acts = 0, running = true         // The first action runs until this is false.
    private var run: Task<String,Error>?

    init() {
        _ = NSApplication.shared
        let clock = clock, fake = fake
        app = Controller(clock:clock,quiet:.earlier)
        app.renderOffscreen = true
        executor = TandemInput.Executor(testSink:fake)
        loop = Loop(executor:executor,log:fake)
        app.attach(loop,executor:executor,voice:true)
        var count: () -> Int = { 0 }, busy: () -> Bool = { false }
        brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
            if count() == 1 { while busy() { try Task.checkCancellation(); await Task.yield() } }
            return BatchResult([.ok])
        },confirm:{ _ in false })
        count = { [unowned self] in acts += 1; return acts }
        busy = { [weak self] in self?.running == true }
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
        let ticket = executor.generation
        emit(#"{"type":"session.input_transcript.delta","delta":"\#(words)"}"#)
        await drain()
        // Words end nothing: the action still runs and nothing new was asked.
        try #require(acts == 1 && fake.captures == 1 && creates == 1 && executor.generation == ticket)
    }
    // The action finishes. Its result takes the words to the model.
    func land() async {
        emit(#"{"type":"response.completed","response":{"id":"old"}}"#)
        running = false
        await until { creates == 2 }
        await drain()
    }
    func told(_ words: String) -> Int { fake.sent.filter { String(describing:$0).contains(words) }.count }
    func finish() { app.stop(); fake.close(); run?.cancel(); app.detach() }
}

@MainActor @Test(arguments:["button","menu","escape","globalShortcut","panelShortcut","mute"])
func localControlCancelsSpeechRecovery(route: String) async throws {
    let desk = SpeechDesk()
    desk.app.limits = .timed   // The limits are optional now. This test covers them.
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
    desk.clock.advance(.seconds(4))
    await desk.drain()
    #expect(desk.creates == 1 && desk.acts == 1 && desk.told("Use bold") == 0)
    #expect(desk.app.busy == (route == "mute"))
    if route == "mute" {
        #expect(desk.loop.microphoneMuted)
        // Muting ends nothing that runs. The words said before it still arrive.
        await desk.land()
        #expect(desk.creates == 2 && desk.told("Use bold") == 1)
        desk.emit(#"{"type":"response.created","response":{"id":"new"}}"#)
        desk.emit(#"{"type":"response.output_text.done","text":"Bold it is."}"#)
        desk.emit(#"{"type":"response.completed","response":{"id":"new"}}"#)
        await desk.drain()
        desk.clock.advance(.seconds(60))
        await desk.until { desk.loop.onStandby }
        #expect(desk.loop.onStandby)
    }
}

// Words over a running action reach the model with its result. Every way that turn can end leaves
// Thinking for a state the user can act in.
@MainActor @Test(arguments:["text","empty","unanswered"]) func spokenRecoveryNeverStaysThinking(path: String) async throws {
    let desk = SpeechDesk()
    desk.app.limits = .timed   // The limits are optional now. This test covers them.
    defer { desk.finish() }
    try await desk.speak("Stop")
    desk.emit(#"{"type":"session.output_transcript.delta","delta":"Okay"}"#)
    await desk.drain()
    await desk.land()
    #expect(desk.creates == 2 && desk.loop.responseInFlight && desk.told("Stop") == 1)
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
        await desk.drain()
    }
    desk.executor.observe(.init(kind:.keyDown,keyCode:7,time:1))
    desk.executor.observe(.init(kind:.keyUp,keyCode:7,time:1.1))
    #expect(throws:InputFailure.interrupted) { try desk.loop.checkInput() }   // The user's hand ends the action.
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

// Typed words during work are delivered at once. Nothing typed is dropped or left behind.
@MainActor @Test func typedInstructionDuringWorkIsDelivered() async throws {
    let desk = SpeechDesk()
    defer { desk.finish() }
    try await desk.speak("Use bold")
    let field = try #require(desk.app.bubble.views[1].subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
    #expect(field.isEnabled && desk.app.bubble.accepts())
    desk.app.bubble.enter("Also underline it")
    await desk.until { desk.loop.currentRequest == "Also underline it" }
    #expect(desk.loop.currentRequest == "Also underline it" && field.stringValue.isEmpty)
    await desk.until { desk.creates == 2 }
    desk.clock.advance(.seconds(3))
    await desk.drain()
    #expect(desk.creates == 2 && desk.app.busy && !desk.loop.paused)
    #expect(desk.fake.rows.contains { $0["type"] as? String == "request" && $0["text"] as? String == "Also underline it" })
    #expect(desk.told("Use bold") == 1)        // The words said before the typing are not lost.
}

// A second typed request during a wait is delivered, the running action is
// revoked, and the earlier request travels with it.
@MainActor @Test func secondTypedRequestDuringAWaitKeepsTheFirst() async throws {
    let d = SpeechDesk()
    let run = Task { try await d.brain.run {} }
    defer { d.finish(); run.cancel() }
    d.loop.onReady?()
    d.app.bubble.send("Wait for READY, then write FINISH")
    await d.until { d.creates == 1 }
    d.emit(#"{"type":"response.created","response":{"id":"wait"}}"#)
    d.act("watch")
    await d.until { d.acts == 1 }
    let before = d.executor.generation
    #expect(d.app.bubble.accepts())
    d.app.bubble.send("Also write BLUE")
    await d.until { d.creates == 2 }
    await d.drain()
    #expect(d.creates == 2 && d.acts == 1 && d.app.busy && !d.loop.paused)
    #expect(d.executor.generation > before && d.executor.heldCount == 0)
    #expect(d.loop.currentRequest == "Also write BLUE")
    let note = try #require(d.fake.rows.compactMap { $0["takeover"] as? Object }.last)
    #expect(note["previous_request"] as? String == "Wait for READY, then write FINISH")
    #expect(note["current_request"] as? String == "Also write BLUE")
    let calls = d.fake.rows.filter { $0["type"] as? String == "interrupted_call" }
    #expect(calls.count == 1 && calls[0]["reason"] as? String == "typed")
    #expect(!d.fake.rows.contains { $0["type"] as? String == "stop" })
}

// With no limits set, silence and a long pause never end the session or stop the screen share.
@MainActor @Test func sessionStaysAvailableThroughSilenceAndAPause() async throws {
    let d = SpeechDesk()
    let run = Task { try await d.brain.run {} }
    defer { d.finish(); run.cancel() }
    d.loop.onReady?()
    await d.drain()
    for _ in 0..<25 {
        d.clock.advance(.seconds(3600))
        await d.drain()
    }
    #expect(d.app.busy && !d.loop.onStandby && d.app.bubble.accepts())
    #expect(!d.fake.rows.contains { $0["type"] as? String == "stop" })
    // A request still works after 25 quiet hours.
    d.app.bubble.send("Write a list")
    await d.until { d.creates == 1 }
    d.emit(#"{"type":"response.created","response":{"id":"work"}}"#)
    d.act("one")
    await d.until { d.acts == 1 }
    // The user takes over and leaves it for ten minutes.
    d.executor.observe(.init(kind:.keyDown,keyCode:7,time:1))
    #expect(throws:InputFailure.interrupted) { try d.loop.checkInput() }
    #expect(d.loop.paused && d.app.pauseDeadline == nil)
    d.clock.advance(.seconds(600))
    await d.drain()
    #expect(d.app.busy && d.loop.paused)
    #expect(!d.fake.rows.contains { $0["type"] as? String == "stop" })
}

// Stop during work ends the work and the voice session. The composer stays,
// idle and typed-only, and nothing from the stopped work can run later.
@MainActor @Test func stopDuringWorkLeavesATypedOnlyIdleComposer() async throws {
    let d = SpeechDesk()
    let run = Task { try await d.brain.run {} }
    defer { d.app.pendingStart = nil; d.finish(); run.cancel() }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-stop-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let memory = try MemoryStore(directory:folder,enabled:true)
    d.loop.memory = memory
    d.loop.onReady?()
    #expect(d.app.nextSessionUsesMicrophone)
    d.app.bubble.send("Write CEDAR, wait, then write MAPLE")
    await d.until { d.creates == 1 }
    d.emit(#"{"type":"response.created","response":{"id":"work"}}"#)
    d.act("cedar")
    await d.until { d.acts == 1 }
    d.app.bubble.cancel("Stopped")
    await d.drain()
    #expect(!d.app.busy && d.executor.heldCount == 0)
    let stop = try #require(d.fake.rows.last { $0["type"] as? String == "stop" })
    #expect(stop["control"] as? String == "button")
    // The composer is still there, idle and ready for typing.
    let field = try #require(d.app.bubble.views[1].subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
    #expect(field.isEnabled && d.app.bubble.accepts() && !d.app.bubble.minimized)
    #expect(!d.app.nextSessionUsesMicrophone)
    // MAPLE never runs, even if the stopped work sends it late.
    d.act("maple")
    d.clock.advance(.seconds(600))
    await d.drain()
    #expect(d.acts == 1)
    #expect(throws:(any Error).self) { try d.brain.text("late") }
    // The stopped task is remembered for a later session, as stopped.
    let later = try MemoryStore(directory:folder,enabled:true)
    #expect(later.tasks.map(\.reason) == [.paused] && later.tasks.first?.title == "Write CEDAR, wait, then write MAPLE")
    // Words typed before the old session has finished closing are kept for the next one.
    d.app.bubble.send("Write BIRCH")
    #expect(d.app.pendingStart == "Write BIRCH" && !d.app.nextSessionUsesMicrophone)
}

@MainActor @Test func onlyTheStopButtonMakesTheNextSessionTypedOnly() async throws {
    for route in ["button","panelShortcut","menu"] {
        let d = SpeechDesk()
        d.loop.onReady?()
        switch route {
        case "button": d.app.bubble.cancel("Stopped")
        case "panelShortcut": d.app.bubble.cancel(PanelKeys.periodStop)
        default: d.app.stop(control:.menu)
        }
        #expect(!d.app.busy && d.app.nextSessionUsesMicrophone == (route != "button"))
        d.finish()
    }
}

@MainActor @Test func manualReviewTabDoesNotApproveOrPause() async throws {
    let d = SpeechDesk()
    defer { d.finish() }
    d.loop.onReady?()
    await d.drain()
    let asking = Task { await d.app.confirm("Approve Send?") }
    await d.until { d.app.decision.pending }
    let tab = try #require(Keys.codes["tab"])
    #expect(d.app.handle(.init(kind:.keyDown,keyCode:tab,time:1)))
    #expect(d.app.handle(.init(kind:.keyUp,keyCode:tab,time:1.1)))
    #expect(d.app.decision.pending)
    d.app.bubble.choose(false)
    #expect(await asking.value == false)
    #expect(!d.app.handle(.init(kind:.keyDown,keyCode:tab,time:2)))
}

// No, or no answer before expiry, denies the effect. The session stays open.
@MainActor @Test(arguments:["no","timeout","escape"]) func declinedApprovalKeepsTheSessionOpen(route: String) async throws {
    let d = SpeechDesk()
    defer { d.finish() }
    d.loop.onReady?()
    await d.drain()
    let asking = Task { await d.app.confirm("Approve Send?") }
    await d.until { panelText(d.app).contains("Approve Send?") }
    switch route {
    case "no": d.app.bubble.choose(false)
    case "escape": _ = d.app.handle(.init(kind:.keyDown,keyCode:53,time:1))
    default:
        await d.until { d.clock.waiting(in:.seconds(15)) }
        d.clock.advance(.seconds(15))
    }
    #expect(await asking.value == false)
    #expect(d.app.busy && panelText(d.app).contains(route == "timeout" ? "Review expired" : "Declined"))
    #expect(d.app.decision.expired == (route == "timeout"))
    #expect(!d.fake.rows.contains { $0["type"] as? String == "stop" })
    // The next typed request is taken in the same session.
    d.app.bubble.send("Something else")
    await d.until { d.loop.currentRequest == "Something else" }
    #expect(d.loop.currentRequest == "Something else" && d.app.busy)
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

// The timer tests above were written for the old 100 ms and 400 ms windows.
extension QuietTiming { static let earlier = QuietTiming(pointer:.milliseconds(100),keys:.milliseconds(400)) }

// Trial values: the pointer must rest about 1.2 s and keys 2 s before Tandem looks again.
// Each new movement restarts the wait, and saved values recalibrate it within bounds.
@MainActor @Test func quietWindowsStartAtTrialValuesAndRecalibrate() throws {
    let clock = ManualClock(), start = clock.now
    var input = PhysicalInput(now:start)
    #expect(input.quiet == QuietTiming(pointer:.milliseconds(1200),keys:.milliseconds(2000)))
    input.observe(.init(kind:.mouseMove,time:1),now:start)
    #expect(input.quietUntil == start + .milliseconds(1200))
    input.observe(.init(kind:.mouseMove,time:2),now:start + .milliseconds(900))
    #expect(input.quietUntil == start + .milliseconds(2100))
    input.observe(.init(kind:.keyDown,keyCode:7,time:3),now:start + .seconds(1))
    input.observe(.init(kind:.keyUp,keyCode:7,time:3),now:start + .seconds(1))
    #expect(input.quietUntil == start + .seconds(3))
    // A later, shorter pointer wait never shortens a key wait already running.
    input.observe(.init(kind:.mouseMove,time:4),now:start + .milliseconds(1100))
    #expect(input.quietUntil == start + .seconds(3))
    let name = "tandem-quiet-" + UUID().uuidString
    let saved = try #require(UserDefaults(suiteName:name))
    defer { saved.removePersistentDomain(forName:name) }
    #expect(QuietTiming.saved(saved) == QuietTiming())
    saved.set(1500,forKey:"quietPointerMs"); saved.set(5,forKey:"quietKeysMs")
    #expect(QuietTiming.saved(saved) == QuietTiming(pointer:.milliseconds(1500),keys:.milliseconds(100)))
    saved.set(99_999,forKey:"quietKeysMs")
    #expect(QuietTiming.saved(saved).keys == .seconds(10))
}

// × ends work, voice and capture like the square, and also hides the composer.
@MainActor @Test func closeEndsTheSessionAndHidesTheComposer() async throws {
    let d = SpeechDesk()
    let run = Task { try await d.brain.run {} }
    defer { d.finish(); run.cancel() }
    d.loop.onReady?()
    d.app.bubble.send("Write CEDAR, wait, then write MAPLE")
    await d.until { d.creates == 1 }
    d.emit(#"{"type":"response.created","response":{"id":"work"}}"#)
    d.act("cedar")
    await d.until { d.acts == 1 }
    try #require(d.acts == 1)
    let view = d.app.bubble.views[1]
    let close = try #require(view.subviews.compactMap { $0 as? NSButton }.first { $0.title == "×" })
    #expect(close.isHidden)
    d.app.bubble.hover(true)
    #expect(!close.isHidden)
    close.performClick(nil)
    await d.drain()
    #expect(!d.app.busy && d.executor.heldCount == 0 && d.app.bubble.minimized && !d.app.nextSessionUsesMicrophone)
    #expect(d.fake.rows.last { $0["type"] as? String == "stop" }?["control"] as? String == "button")
    d.act("maple")
    d.clock.advance(.seconds(600))
    await d.drain()
    #expect(d.acts == 1)
    // While the previous loop is attached, opening the bubble selects the saved
    // voice setting without launching another session in this test.
    #expect(d.app.typedOnly)
    d.app.bubble.start()
    #expect(!d.app.typedOnly)
}

// A Controller built in a test opens no memory file. Only the running app loads the real one.
@MainActor @Test func testsNeverOpenTheRealMemoryFile() throws {
    let c = Controller()
    #expect(c.memory == nil)
    #expect(c.eraseMemory() != nil && c.memorySummary().contains("could not be opened"))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-menu-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    c.loadMemory(folder:folder,enabled:true)
    let store = try #require(c.memory)
    #expect(store.file.path.hasPrefix(folder.path))
    // Inspect.
    _ = try store.remember("The sample printer is called Maple",origin:.user,session:"test")
    #expect(c.memorySummary().contains("Maple"))
    // Edit by hand: the next look shows the change, and a pasted key is left out and reported.
    var text = try String(contentsOf:store.file,encoding:.utf8)
    text = text.replacingOccurrences(of:"Maple",with:"Cedar")
    try text.write(to:store.file,atomically:true,encoding:.utf8)
    #expect(c.memorySummary().contains("Cedar") && !c.memorySummary().contains("Maple"))
    // Off: nothing is shown or recalled. On again: the note is still there.
    #expect(c.setMemory(false) == nil && c.memorySummary() == MemoryStore.offText)
    #expect(c.setMemory(true) == nil && c.memorySummary().contains("Cedar"))
    // A failed erase says so and erases nothing.
    try FileManager.default.setAttributes([.posixPermissions:0o500],ofItemAtPath:folder.path)
    let problem = c.eraseMemory()
    try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:folder.path)
    #expect(problem?.hasPrefix("Nothing was erased") == true && store.notes.count == 1)
    #expect(c.eraseMemory() == nil && store.notes.isEmpty && !FileManager.default.fileExists(atPath:store.file.path))
}

@MainActor @Test func memoryIsOnUnlessTheUserTurnedItOff() throws {
    let name = "tandem-memory-" + UUID().uuidString
    let saved = try #require(UserDefaults(suiteName:name))
    defer { saved.removePersistentDomain(forName:name) }
    #expect(Controller.memoryOn(saved))
    saved.set(false,forKey:"memory")
    #expect(!Controller.memoryOn(saved))
}

@Test func recoveryAdviceRequiresEvidenceOfNetworkFailure() {
    let privateDetail = "Private diagnostic text"
    for notice in [SessionNotice.stop(privateDetail),SessionNotice.failure(Failure(privateDetail))] {
        #expect(!notice.contains(privateDetail))
        #expect(!notice.contains("connection"))
        #expect(notice.contains("result"))
    }
    #expect(SessionNotice.failure(URLError(.notConnectedToInternet)).contains("connection"))
    #expect(SessionNotice.failure(URLError(.badURL)).contains("result"))
    #expect(SessionNotice.failure(InputFailure.stale).contains("screen changed"))
}

// After Stop the composer says what works now: typing, or the mic.
@MainActor @Test func stoppedMessageMatchesTheIdleComposer() {
    for reason in ["Stopped","Esc pressed twice",PanelKeys.periodStop] {
        let text = SessionNotice.stop(reason)
        #expect(text.contains("Type a request") && !text.contains("Click the bubble"))
    }
}

#if DEBUG
@MainActor @Test(arguments:[false,true]) func draftDuringGap(takeover: Bool) async throws {
    let d = SpeechDesk()
    defer { d.finish() }
    d.loop.onReady?()
    d.loop.clock = d.clock
    let trial = Task {
        try await d.loop.sustain(renew:true) { seed in
            if seed != nil { d.loop.reconnected(); return "ready" }
            if takeover { d.executor.observe(.init(kind:.keyDown,keyCode:7,time:1)) }
            throw Failure(LiveBrain.closedMessage)
        }
    }
    defer { trial.cancel() }
    await d.until { d.clock.waiting(in:.seconds(1)) }
    try #require(d.clock.waiting(in:.seconds(1)))
    try #require(d.loop.reconnecting && d.loop.paused == takeover)
    let draft = "  Keep the new title  "
    d.app.bubble.enter(draft)
    #expect(d.app.bubble.draft == draft)
    d.clock.advance(.seconds(1))
    #expect(try await trial.value == "ready")
    #expect(d.app.bubble.draft == draft && d.creates == 0 && d.app.busy)
    d.app.bubble.enter(d.app.bubble.draft)
    await d.until { d.creates == 1 }
    #expect(d.app.bubble.draft.isEmpty && d.creates == 1 && !d.loop.paused)
}

// A session that has not connected yet, with the real controller, loop and brain.
// Only the service, the screen and the keyboard are stand-ins.
@MainActor private final class StartDesk {
    let clock = ManualClock(), app: Controller
    init() {
        _ = NSApplication.shared
        app = Controller(clock:clock,quiet:.earlier)
        app.renderOffscreen = true
    }
    struct Peer { let fake: OfflineDesktop, executor: TandemInput.Executor, loop: Loop, brain: LiveBrain }
    // What Controller.open does once permissions and the key are in place.
    func peer(shot: ((OfflineDesktop) throws -> LiveBrain.Snapshot)? = nil,
              settle: @escaping () async throws -> Bool = { true }) -> Peer {
        let fake = OfflineDesktop(), executor = TandemInput.Executor(testSink:fake)
        let loop = Loop(executor:executor,log:fake)
        app.attach(loop,executor:executor,voice:false)
        loop.clock = clock
        let brain = LiveBrain(transport:fake,log:fake,settle:settle,capture:{ try shot?(fake) ?? fake.shot() },execute:{ _,_ in
            Issue.record("Unexpected action")
            return BatchResult([])
        },confirm:{ _ in false })
        brain.clock = clock     // Without it the retry after 20 seconds of silence runs on real time.
        return Peer(fake:fake,executor:executor,loop:loop,brain:brain)
    }
    func up(_ p: Peer) { p.loop.enableTakeover(p.brain,bridge:ToolBridge(executor:p.executor)) }
    func until(_ done: () -> Bool) async { for _ in 0..<5000 where !done() { await Task.yield() } }
    func drain() async { for _ in 0..<500 { await Task.yield() } }
    // The words the service received, in order.
    static func sent(_ p: Peer) -> [String] {
        p.fake.sent.compactMap { event in
            guard let item = event["item"] as? Object, item["role"] as? String == "user",
                  let parts = item["content"] as? [Object] else { return nil }
            return parts.compactMap { $0["text"] as? String }.first
        }.filter { $0.hasPrefix("Write") }
    }
    // The next turn: a new session, Return on the words in the field, then a good connection.
    func nextTurn() async -> Peer {
        let next = peer(), words = app.bubble.draft
        app.bubble.enter(words)
        up(next)
        next.loop.onReady?()
        await until { next.fake.creates > 0 }
        await drain()
        return next
    }
}

// The connection never comes up. Nothing was sent, so the words go back to the field.
@MainActor @Test(arguments:["throws","givesUp","failedStop"]) func aFailedConnectionReturnsTheUnsentRequest(route: String) async throws {
    let d = StartDesk(), first = d.peer()
    d.app.bubble.enter("Write OAK")
    #expect(d.app.bubble.draft.isEmpty)
    let run = Task {
        await d.app.serve(first.fake) {
            switch route {
            case "throws": throw Failure("HTTP 503")
            case "failedStop":
                first.loop.stop("Screen capture ended",failure:SessionIssue.captureStart)
                return "Screen capture ended"
            default: return try await first.loop.sustain(renew:true) { _ in throw Failure(LiveBrain.closedMessage) }
            }
        }
    }
    for _ in 0..<12 where route == "givesUp" {
        await d.drain()
        d.clock.advance(.seconds(30))
    }
    await run.value
    #expect(!d.app.busy && first.fake.creates == 0)
    #expect(d.app.bubble.draft == "Write OAK")
    let next = await d.nextTurn()
    #expect(StartDesk.sent(next) == ["Write OAK"] && next.fake.creates == 1 && StartDesk.sent(first).isEmpty)
    #expect(d.app.bubble.draft.isEmpty && d.app.busy)
    d.app.stop(); d.app.detach()
}

// Newer typing stays in the field. The message still shows the request it replaced.
@MainActor @Test func aFailedConnectionKeepsNewerTypingAndNamesTheUnsentRequest() async throws {
    let d = StartDesk(), first = d.peer()
    d.app.bubble.enter("Write OAK")
    d.app.bubble.restoreDraft("Write PINE")
    await d.app.serve(first.fake) { throw Failure("HTTP 503") }
    #expect(d.app.bubble.draft == "Write PINE" && first.fake.creates == 0)
    #expect(panelText(d.app).contains("Not started: Write OAK"))
    let next = await d.nextTurn()
    #expect(StartDesk.sent(next) == ["Write PINE"])
    d.app.stop(); d.app.detach()
}

// The first connection drops before it was ready and the second works. The request goes out
// once, and the user's hands still interrupt.
@MainActor @Test func aDropBeforeReadySendsTheWaitingRequestOnce() async throws {
    let d = StartDesk(), p = d.peer()
    d.app.bubble.enter("Write OAK")
    var tries = 0
    let run = Task {
        try await p.loop.sustain(renew:true) { seed in
            tries += 1
            if tries < 3 { throw Failure(LiveBrain.closedMessage) }
            #expect(seed != nil)
            d.up(p)
            p.loop.reconnected()
            while !Task.isCancelled && d.app.busy { await Task.yield() }
            return "Stopped"
        }
    }
    defer { run.cancel() }
    for wait in [1,2] {
        await d.until { d.clock.waiting(in:.seconds(wait)) }
        d.clock.advance(.seconds(wait))
    }
    await d.until { p.fake.creates > 0 }
    await d.drain()
    #expect(tries == 3 && StartDesk.sent(p) == ["Write OAK"] && p.fake.creates == 1)
    let before = p.executor.generation
    p.executor.observe(.init(kind:.keyDown,keyCode:7,time:1))
    #expect(p.executor.generation > before)
    // A later drop repeats nothing.
    p.loop.onGap?(true); p.loop.onGap?(false)
    await d.drain()
    #expect(StartDesk.sent(p) == ["Write OAK"] && p.fake.creates == 1)
    d.app.stop(); d.app.detach()
}

// The session connected but the first screenshot failed, so the request never left.
@MainActor @Test(arguments:["","Write PINE"]) func aFailedFirstLookReturnsTheRequest(newer: String) async throws {
    let d = StartDesk(), first = d.peer(shot:{ _ in throw SessionIssue.noFreshFrame })
    d.app.bubble.enter("Write OAK")
    d.up(first)
    first.loop.onReady?()
    d.app.bubble.restoreDraft(newer)
    await d.until { !d.app.busy }
    await d.drain()
    let kept = newer.isEmpty ? "Write OAK" : newer
    #expect(!d.app.busy && first.fake.creates == 0 && StartDesk.sent(first).isEmpty)
    #expect(d.app.bubble.draft == kept && panelText(d.app).contains("Not started: Write OAK") == !newer.isEmpty)
    d.app.detach()
    let next = await d.nextTurn()
    #expect(StartDesk.sent(next) == [kept] && next.fake.creates == 1)
    d.app.stop(); d.app.detach()
}

// The words left but the go-ahead failed, so no work began. They return to the field,
// and only the user can send them again: a new session on its own sends nothing.
@MainActor @Test func aHalfSentRequestReturnsButNeverResendsItself() async throws {
    let d = StartDesk(), first = d.peer()
    first.fake.refusesCreate = true
    d.app.bubble.enter("Write OAK")
    d.up(first)
    first.loop.onReady?()
    await d.until { !d.app.busy }
    await d.drain()
    #expect(StartDesk.sent(first) == ["Write OAK"] && first.fake.creates == 0 && !d.app.busy)
    #expect(d.app.bubble.draft == "Write OAK")
    d.app.detach()
    let next = d.peer()
    d.up(next)
    next.loop.onReady?()
    await d.drain()
    #expect(next.fake.sent.isEmpty && d.app.bubble.draft == "Write OAK" && d.app.busy)
    d.app.stop(); d.app.detach()
}

// The connection fails after it was ready and before the first screenshot. The same rules hold.
// The loop reports some failures itself. The service's own error reaches only the controller.
@MainActor @Test(arguments:["","Write PINE"],[true,false])
func aLossDuringTheFirstLookReturnsTheRequest(newer: String, reported: Bool) async throws {
    let d = StartDesk(), first = d.peer()
    d.app.bubble.enter("Write OAK")
    d.up(first)
    first.loop.onReady?()
    d.app.bubble.restoreDraft(newer)
    if reported {
        first.loop.stop("Screen capture ended",failure:SessionIssue.captureStart)
        d.app.detach()
    } else {
        first.brain.close()   // Loop.attempt closes the connection before its error gets here.
        d.app.update(.fail,nil,failure:Failure("Session expired"))
        d.app.detach()
    }
    // It is all back by the time the session has ended. The old submission changes nothing later.
    let shown = panelText(d.app)
    #expect(shown.hasSuffix("\nNot started: Write OAK") == !newer.isEmpty)
    #expect(d.app.bubble.draft == (newer.isEmpty ? "Write OAK" : newer))
    await d.drain()
    #expect(!d.app.busy && first.fake.sent.isEmpty)
    #expect(d.app.bubble.draft == (newer.isEmpty ? "Write OAK" : newer))
    #expect(panelText(d.app) == shown)
    // A new session sends nothing until the user presses Return.
    let next = d.peer()
    d.up(next)
    next.loop.onReady?()
    await d.drain()
    #expect(next.fake.sent.isEmpty && d.app.busy)
    d.app.stop(); d.app.detach()
}

// Stop, right after the connection is ready and before the request has gone out, cancels it.
// Its words never come back, not even once the next session is open. Newer typing stays.
@MainActor @Test(arguments:["button","menu","escape","globalShortcut","panelShortcut"],[false,true])
func aStoppedRequestNeverComesBack(route: String, reopen: Bool) async throws {
    for newer in ["","Write PINE"] {
        let d = StartDesk(), first = d.peer()
        d.app.bubble.enter("Write OAK")
        d.up(first)
        first.loop.onReady?()
        switch route {
        case "button": d.app.bubble.cancel("Stopped")
        case "menu": d.app.stop(control:.menu)
        case "escape": for time in [2.0,2.1] { _ = d.app.handle(.init(kind:.keyDown,keyCode:53,time:time)) }
        case "globalShortcut": d.app.shortcut.stop()
        default: d.app.bubble.cancel(PanelKeys.periodStop)
        }
        #expect(!d.app.busy && d.app.bubble.draft.isEmpty)
        d.app.detach()
        let next = reopen ? d.peer() : nil
        if let next { d.up(next); next.loop.onReady?() }
        d.app.bubble.restoreDraft(newer)
        await d.drain()
        #expect(d.app.bubble.draft == newer && !panelText(d.app).contains("OAK") && d.app.busy == reopen)
        #expect(first.fake.sent.isEmpty && next?.fake.sent.isEmpty != false)
        d.app.stop(); d.app.detach()
    }
}

// Words sent twice while connecting go out together, in order.
@MainActor @Test func twoRequestsWhileConnectingBothGoOut() async throws {
    let d = StartDesk(), p = d.peer()
    d.app.bubble.enter("Write OAK")
    d.app.bubble.enter("Then write PINE")
    d.up(p)
    p.loop.onReady?()
    await d.until { p.fake.creates > 0 }
    await d.drain()
    #expect(StartDesk.sent(p) == ["Write OAK\nThen write PINE"] && p.fake.creates == 1)
    // The same holds for words typed while a stopped session is still closing.
    d.app.stop()
    d.app.bubble.enter("Write BIRCH")
    d.app.bubble.enter("Then write ELM")
    #expect(d.app.pendingStart == "Write BIRCH\nThen write ELM" && p.fake.creates == 1)
    d.app.pendingStart = nil
    d.app.detach()
}

// Once a request has gone out, a later failure never offers it again. A newer draft stays.
@MainActor @Test(arguments:["","Write PINE"]) func aSentRequestIsNeverReturned(draft: String) async throws {
    let d = StartDesk(), p = d.peer()
    d.app.bubble.enter("Write OAK")
    d.up(p)
    p.loop.onReady?()
    await d.until { p.fake.creates == 1 }
    await d.drain()
    d.app.bubble.restoreDraft(draft)
    await d.app.serve(p.fake) { throw Failure("Session expired") }
    #expect(StartDesk.sent(p) == ["Write OAK"] && !d.app.busy)
    #expect(d.app.bubble.draft == draft && !panelText(d.app).contains("OAK"))
}

// Stop is a choice. It clears waiting words, and an answer to an approval is never kept as a request.
@MainActor @Test func stopAndApprovalAnswersLeaveNothingBehind() async throws {
    let d = StartDesk(), first = d.peer()
    d.app.bubble.enter("Write OAK")
    d.app.stop(); d.app.detach()
    #expect(d.app.bubble.draft.isEmpty)
    _ = d.peer()
    d.app.update(.confirm,"Approve Send?")
    d.app.bubble.restoreDraft("yes")
    d.app.update(.fail,nil,failure:Failure("HTTP 503"))
    #expect(d.app.bubble.draft.isEmpty && first.fake.creates == 0)
    d.app.detach()
}

// Holds a first screenshot until the test lets it go.
@MainActor private final class Gate {
    var open = false
    func wait() async throws -> Bool { while !open { try Task.checkCancellation(); await Task.yield() }; return true }
}

// A session fails with its request still waiting. The words are back before anything else can
// open, and nothing left over from it reaches the next session, which sends only its own request.
@MainActor @Test(arguments:["","Write PINE"],["before","during"])
func aFailedRequestIsBackBeforeTheNextSessionOpens(newer: String, look: String) async throws {
    let d = StartDesk(), gate = Gate(), first = d.peer(settle:gate.wait)
    d.app.bubble.enter("Write OAK")
    d.up(first)
    first.loop.onReady?()
    if look == "during" { await d.drain() }
    d.app.bubble.restoreDraft(newer)
    first.loop.stop("Screen capture ended",failure:SessionIssue.captureStart)
    d.app.detach()
    #expect(d.app.bubble.draft == (newer.isEmpty ? "Write OAK" : newer))
    #expect(panelText(d.app).contains("Not started: Write OAK") == !newer.isEmpty)
    let next = d.peer()
    d.up(next)
    next.loop.onReady?()
    d.app.bubble.enter("Write BIRCH")
    gate.open = true
    await d.until { next.fake.creates == 1 }
    await d.drain()
    #expect(d.app.bubble.draft.isEmpty && !panelText(d.app).contains("OAK") && d.app.busy)
    #expect(StartDesk.sent(next) == ["Write BIRCH"] && next.fake.creates == 1 && first.fake.sent.isEmpty)
    d.app.stop(); d.app.detach()
}

// Every callback of an ended session is spent. None may start, pause, answer for or end the next one.
@MainActor @Test func callbacksOfAnEndedSessionNeverReachTheNext() async throws {
    let d = StartDesk(), first = d.peer()
    d.up(first)
    first.loop.onReady?()
    let old = first.loop
    d.app.stop(control:.menu); d.app.detach()
    let next = d.peer()
    d.up(next)
    d.app.bubble.enter("Write BIRCH")
    old.onReady?(); old.onGap?(false)
    await d.drain()
    #expect(next.fake.sent.isEmpty)
    next.loop.onReady?()
    await d.until { next.fake.creates == 1 }
    await d.drain()
    let visible = panelText(d.app)
    let late: [(String,() -> Void)] = [
        ("answer",{ old.onAnswer?("old") }),("voice",{ old.onVoiceReply?("old") }),("notice",{ old.onNotice?("old") }),
        ("act",{ old.onAct?() }),("speech",{ old.onSpeech?() }),("standby",{ old.onSpeechStandby?() }),
        ("gap",{ old.onGap?(true) }),("activity",{ old.onResponseActivity?(true); old.onResponseActivity?(false) }),
        ("pause",{ old.onPause?("old") }),("resume",{ old.onResumeSpeech?() }),("ready",{ old.onReady?() }),
        ("request stop",{ old.onRequestStop?() }),("batch",{ old.onApprovedBatchEnd?() }),("stop",{ old.onStop?("old") })]
    for (name,fire) in late {
        fire()
        #expect(panelText(d.app) == visible && d.app.busy,"\(name)")
    }
    // An approval belongs to the session that asked. The old session's end does not answer it.
    let asking = Task { await d.app.confirm("Approve Send?") }
    await d.until { panelText(d.app).contains("Approve Send?") }
    old.onStop?("old"); old.onPause?("old"); old.onRequestStop?()
    await d.drain()
    #expect(panelText(d.app).contains("Approve Send?"))
    d.app.bubble.choose(true)
    #expect(await asking.value)
    #expect(StartDesk.sent(next) == ["Write BIRCH"] && d.app.busy)
    d.app.stop(); d.app.detach()
}

// The old session's run and its open approval both finish after the next session has started.
@MainActor @Test(arguments:[true,false]) func anEndedSessionFinishesWithoutTouchingTheNext(throwing: Bool) async throws {
    let d = StartDesk(), gate = Gate(), first = d.peer()
    let run = Task {
        await d.app.serve(first.fake) {
            _ = try await gate.wait()
            if throwing { throw Failure("old error") }
            return "old answer"
        }
    }
    d.up(first)
    first.loop.onReady?()
    await d.drain()
    let asking = Task { await d.app.confirm("Approve Send?") }
    await d.until { panelText(d.app).contains("Approve Send?") }
    d.app.stop(control:.menu); d.app.detach()
    let next = d.peer()
    d.up(next)
    next.loop.onReady?()
    let visible = panelText(d.app)
    gate.open = true
    await run.value
    #expect(await asking.value == false)
    #expect(d.app.busy && panelText(d.app) == visible)
    d.app.bubble.enter("Write BIRCH")
    await d.until { next.fake.creates == 1 }
    #expect(StartDesk.sent(next) == ["Write BIRCH"])
    d.app.stop(); d.app.detach()
}

// The user takes over before the request has gone out. It waits with the session: a failure gives it
// back, Stop drops it, and once the recheck has carried it a later failure never offers it again.
@MainActor @Test(arguments:["fails","stops","resumes"]) func aRequestHeldByATakeoverIsKeptUntilItGoesOut(route: String) async throws {
    let d = StartDesk(), gate = Gate(), p = d.peer(settle:gate.wait)
    d.app.bubble.enter("Write OAK")
    d.up(p)
    p.loop.onReady?()
    await d.drain()
    p.executor.observe(.init(kind:.mouseMove,time:1))
    #expect(throws:InputFailure.interrupted) { try p.loop.checkInput() }
    gate.open = true
    await d.drain()
    #expect(p.loop.paused && p.fake.creates == 0 && d.app.bubble.draft.isEmpty)
    if route == "stops" { d.app.bubble.cancel("Stopped") }
    if route == "resumes" {
        for _ in 0..<20 where p.fake.creates == 0 { d.clock.advance(.milliseconds(100)); await d.drain() }
        let note = try #require(p.fake.rows.compactMap { $0["takeover"] as? Object }.last)
        #expect(p.fake.creates == 1 && note["previous_request"] as? String == "Write OAK")
    }
    if route != "stops" { p.loop.stop("Screen capture ended",failure:SessionIssue.captureStart) }
    d.app.detach()
    await d.drain()
    #expect(d.app.bubble.draft == (route == "fails" ? "Write OAK" : ""))
    #expect(!panelText(d.app).contains("OAK") && !d.app.busy)
}

// A second request overtakes the first before either has gone out. A failure gives both back, in
// order. If they go out, the second carries the first, and a later failure offers neither.
@MainActor @Test(arguments:[true,false]) func anOvertakenRequestStaysWithTheNewerOne(sent: Bool) async throws {
    let d = StartDesk(), gate = Gate(), p = d.peer(settle:gate.wait)
    d.app.bubble.enter("Write OAK")
    d.up(p)
    p.loop.onReady?()
    await d.drain()
    d.app.bubble.enter("Write PINE")
    await d.drain()
    #expect(p.fake.creates == 0 && d.app.busy)
    if sent {
        gate.open = true
        await d.until { p.fake.creates == 1 }
        await d.drain()
        let note = try #require(p.fake.rows.compactMap { $0["takeover"] as? Object }.last)
        #expect(note["previous_request"] as? String == "Write OAK" && note["current_request"] as? String == "Write PINE")
    }
    p.loop.stop("Screen capture ended",failure:SessionIssue.captureStart)
    d.app.detach()
    #expect(d.app.bubble.draft == (sent ? "" : "Write OAK\nWrite PINE"))
    gate.open = true
    await d.drain()
    #expect(d.app.bubble.draft == (sent ? "" : "Write OAK\nWrite PINE") && p.fake.creates == (sent ? 1 : 0))
}

// The user's hands arrive before the session has seen the words. They wait in the field, or are
// named when newer typing is there. Nothing goes out by itself.
@MainActor @Test(arguments:["","Write PINE"]) func aTakeoverBeforeTheRequestIsReadReturnsIt(newer: String) async throws {
    let d = StartDesk(), p = d.peer()
    d.app.bubble.enter("Write OAK")
    d.up(p)
    p.loop.onReady?()
    p.executor.observe(.init(kind:.mouseMove,time:1))
    d.app.bubble.restoreDraft(newer)
    await d.drain()
    #expect(p.loop.paused && d.app.busy && p.fake.creates == 0)
    #expect(d.app.bubble.draft == (newer.isEmpty ? "Write OAK" : newer))
    #expect(panelText(d.app).contains("Not started: Write OAK") == !newer.isEmpty)
    d.app.stop(control:.menu); d.app.detach()
    #expect(d.app.bubble.draft.isEmpty)
}

// Several requests typed before the first screenshot. Each reaches the service once, whole and in
// order, in one turn, and none of them goes out again with a later request or after a failure.
@MainActor @Test(arguments:["screenshot","takeover"]) func aBurstOfRequestsGoesOutWholeAndInOrder(route: String) async throws {
    let d = StartDesk(), gate = Gate(), p = d.peer(settle:gate.wait)
    let long = "Write OAK " + String(repeating:"o",count:9_000), middle = "Write PINE " + String(repeating:"p",count:9_000)
    let burst = [long,middle,"Write BIRCH","Write ELM"]
    d.app.bubble.enter(burst[0])
    d.up(p)
    p.loop.onReady?()
    await d.drain()
    for request in burst.dropFirst() { d.app.bubble.enter(request); await d.drain() }
    if route == "takeover" {
        p.executor.observe(.init(kind:.mouseMove,time:1))
        #expect(throws:InputFailure.interrupted) { try p.loop.checkInput() }
    }
    await d.drain()
    #expect(p.fake.creates == 0 && StartDesk.sent(p).isEmpty)
    gate.open = true
    for _ in 0..<20 where p.fake.creates == 0 { await d.drain(); d.clock.advance(.milliseconds(100)) }
    await d.drain()
    #expect(StartDesk.sent(p) == burst && p.fake.creates == 1,"\(p.fake.creates)")
    let note = try #require(p.fake.rows.compactMap { $0["takeover"] as? Object }.last)
    #expect((note["state"] as? String)?.contains("several requests in a row") == true)
    // The next request goes out alone.
    p.loop.onAnswer?("Done")
    d.app.bubble.enter("Write CEDAR")
    await d.until { p.fake.creates == 2 }
    await d.drain()
    #expect(StartDesk.sent(p) == burst + ["Write CEDAR"] && p.fake.creates == 2,"\(p.fake.creates)")
    p.loop.stop("Screen capture ended",failure:SessionIssue.captureStart)
    d.app.detach()
    await d.drain()
    #expect(d.app.bubble.draft.isEmpty && !panelText(d.app).contains("Write"))
}

// A burst that never went out: Stop drops all of it, and a failure gives all of it back in order.
// Stopping only the task keeps the session, and a later request goes out without the stopped ones.
@MainActor @Test(arguments:["stop","fails","task"]) func aBurstThatNeverWentOut(route: String) async throws {
    let d = StartDesk(), gate = Gate(), p = d.peer(settle:gate.wait)
    d.app.bubble.enter("Write OAK")
    d.up(p)
    p.loop.onReady?()
    await d.drain()
    for request in ["Write PINE","Write BIRCH"] { d.app.bubble.enter(request); await d.drain() }
    switch route {
    case "stop": d.app.bubble.cancel("Stopped")
    case "fails": p.loop.stop("Screen capture ended",failure:SessionIssue.captureStart)
    default: #expect(p.loop.stopTask(control:.button))
    }
    gate.open = true
    await d.drain()
    #expect(StartDesk.sent(p).isEmpty && p.fake.creates == 0)
    if route == "task" {
        d.app.bubble.enter("Write CEDAR")
        await d.until { p.fake.creates == 1 }
        await d.drain()
        #expect(StartDesk.sent(p) == ["Write CEDAR"] && d.app.busy)
        d.app.stop(control:.menu)
    }
    d.app.detach()
    #expect(d.app.bubble.draft == (route == "fails" ? "Write OAK\nWrite PINE\nWrite BIRCH" : ""))
}

// Typed requests and lost connections. Each connection gets a new brain the way Loop.attempt makes one.
// The controller, loop, reconnect rules and brains are real. The service and the screen are stand-ins.
@MainActor private final class Rebuilds {
    let desk = StartDesk(), gate = Gate(), first: StartDesk.Peer, links: [OfflineDesktop]
    private(set) var seeds = [[String]](), tries = 0
    private let brains: [LiveBrain]
    private var run: Task<Void,Never>?
    init() {
        let p = desk.peer(settle:gate.wait), later = [OfflineDesktop(),OfflineDesktop()]
        first = p
        links = [p.fake] + later
        brains = [p.brain] + later.map { link in
            LiveBrain(transport:link,log:link,capture:link.shot,execute:{ _,_ in
                Issue.record("Unexpected action")
                return BatchResult([])
            },confirm:{ _ in false })
        }
        // Reconnect advances the simulated desktop by six seconds. Use
        // that same clock for the service's twenty-second silence timer.
        for brain in brains { brain.clock = desk.clock }
    }
    // Connects with OAK typed first. The gate then holds the screenshot each new request needs.
    func open(oakGoesOut: Bool) async {
        desk.app.bubble.enter("Write OAK")
        let loop = first.loop, executor = first.executor
        loop.tasksEnabled = true
        run = Task {
            _ = try? await loop.sustain(renew:true) { [self] seed in
                let live = brains[min(tries,2)]
                tries += 1
                if let seed { seeds.append(seed) }
                loop.attachTasks(live)
                live.seed = seed ?? []
                live.initialFrameReady = true
                live.onAnswer = { loop.onAnswer?($0) }
                defer { live.close() }
                if seed != nil { loop.absorbInput(); loop.restore(live) }
                return try await live.run {
                    loop.enableTakeover(live,bridge:ToolBridge(executor:executor))
                    if seed == nil { loop.policy.up(); loop.onReady?() } else { loop.reconnected() }
                }
            }
        }
        gate.open = true
        start(0)
        await desk.until { links[0].captures > 0 }
        if !oakGoesOut { gate.open = false }
        await desk.drain()
        if oakGoesOut { await desk.until { links[0].creates == 1 }; gate.open = false }
    }
    func start(_ i: Int) { links[i].stream.yield(Data(#"{"type":"session.started"}"#.utf8)) }
    func answer(_ i: Int) async {
        for line in [#"{"type":"response.created","response":{"id":"r\#(i)"}}"#,
                     #"{"type":"response.output_text.done","text":"Written."}"#,
                     #"{"type":"response.completed"}"#] { links[i].stream.yield(Data(line.utf8)) }
        await desk.drain()
    }
    func type(_ requests: [String]) async { for r in requests { desk.app.bubble.enter(r); await desk.drain() } }
    func drop(_ i: Int) async { links[i].stream.finish(); await desk.drain() }
    // Runs the clock past the reconnect wait and any quiet time.
    func reconnect(starts: Bool = true) async {
        let next = tries
        var started = false
        for _ in 0..<60 {
            if starts, tries > next, !started { started = true; start(next) }
            desk.clock.advance(.milliseconds(100)); await desk.drain()
        }
    }
    func sent(_ i: Int) -> [String] {
        links[i].sent.compactMap { event in
            guard let item = event["item"] as? Object, let parts = item["content"] as? [Object] else { return nil }
            return parts.compactMap { $0["text"] as? String }.first
        }.filter { $0.hasPrefix("Write") }
    }
    func history(_ i: Int) -> [String] { seeds[i].filter { $0.contains("Write ") } }
    // Ends the session with a failure, which gives back only words that never left.
    func fail() async -> String {
        first.loop.stop("Screen capture ended",failure:SessionIssue.captureStart)
        await desk.drain()
        return desk.app.bubble.draft
    }
    func finish() { run?.cancel(); desk.app.stop(); desk.app.detach() }
}
// They go out once on the new connection, in order and in one turn. A later drop sends none of them again: they are
// history there, and one question to the model goes on with them.
@MainActor @Test(arguments:[[],["Write PINE","Write BIRCH"]],[false,true])
func requestsWaitingAtADropGoOutOnce(more: [String], takeover: Bool) async throws {
    let r = Rebuilds(), all = ["Write OAK"] + more
    defer { r.finish() }
    await r.open(oakGoesOut:false)
    await r.type(more)
    if takeover {
        r.first.executor.observe(.init(kind:.mouseMove,time:1))
        #expect(throws:InputFailure.interrupted) { try r.first.loop.checkInput() }
        await r.desk.drain()
    }
    await r.drop(0)
    r.gate.open = true
    await r.reconnect()
    #expect(r.sent(0).isEmpty && r.sent(1) == all && r.links[1].creates == 1)
    try #require(r.seeds.count == 1)
    #expect(r.history(0).isEmpty && r.desk.app.busy && r.desk.app.bubble.draft.isEmpty)
    await r.drop(1)
    await r.reconnect()
    try #require(r.seeds.count == 2)
    #expect(r.sent(2).isEmpty && r.links[2].creates == 1 && r.history(1).count == all.count)
    #expect(await r.fail().isEmpty)
}
// A request the old connection sent stays history, whether or not it was answered.
@MainActor @Test(arguments:[false,true],[false,true])
func aSentRequestIsNotSentAgainAfterADrop(answered: Bool, takeover: Bool) async throws {
    let r = Rebuilds()
    defer { r.finish() }
    await r.open(oakGoesOut:true)
    if answered { await r.answer(0) }
    await r.type(["Write PINE","Write BIRCH"])
    if takeover {
        r.first.executor.observe(.init(kind:.mouseMove,time:1))
        #expect(throws:InputFailure.interrupted) { try r.first.loop.checkInput() }
        await r.desk.drain()
    }
    await r.drop(0)
    r.gate.open = true
    await r.reconnect()
    try #require(r.seeds.count == 1)
    #expect(r.sent(0) == ["Write OAK"] && r.sent(1) == ["Write PINE","Write BIRCH"] && r.links[1].creates == 1)
    #expect(r.history(0) == ["Latest request from the user: Write OAK"])
    #expect(await r.fail().isEmpty)
}
// With nothing unsent, a rebuilt connection repeats no words. The open request brings one question to the model.
@MainActor @Test func aDropWithNothingUnsentAsksForNothing() async throws {
    let r = Rebuilds()
    defer { r.finish() }
    await r.open(oakGoesOut:true)
    await r.drop(0)
    await r.reconnect()
    #expect(r.tries == 2 && r.sent(1).isEmpty && r.links[1].creates == 1)
}
@MainActor @Test func waitingRequestsSurviveASecondDropBeforeTheStart() async throws {
    let r = Rebuilds()
    defer { r.finish() }
    await r.open(oakGoesOut:false)
    await r.type(["Write PINE"])
    await r.drop(0)
    r.gate.open = true
    await r.reconnect(starts:false)
    try #require(r.tries == 2)
    await r.drop(1)
    await r.reconnect()
    #expect(r.sent(1).isEmpty && r.sent(2) == ["Write OAK","Write PINE"] && r.links[2].creates == 1)
}
@MainActor @Test func stopDuringTheGapDropsWaitingRequests() async throws {
    let r = Rebuilds()
    defer { r.finish() }
    await r.open(oakGoesOut:false)
    await r.type(["Write PINE"])
    await r.drop(0)
    r.desk.app.stop("Stopped",control:.button)
    r.gate.open = true
    await r.reconnect()
    #expect(!r.desk.app.busy && r.desk.app.bubble.draft.isEmpty && r.sent(1).isEmpty && r.links[1].creates == 0)
}
// The old connection's screenshot returns after the new one sent and finished the request.
// A later failure must not offer finished words again.
@MainActor @Test func aLateOldScreenshotDoesNotBringBackASentRequest() async throws {
    let r = Rebuilds()
    defer { r.finish() }
    await r.open(oakGoesOut:false)
    await r.drop(0)
    await r.reconnect()
    try #require(r.sent(1) == ["Write OAK"] && r.links[1].creates == 1)
    await r.answer(1)
    r.gate.open = true
    await r.desk.drain()
    #expect(r.sent(0).isEmpty && r.links[1].creates == 1)
    #expect(await r.fail().isEmpty)
}
// Words typed after the reconnect go behind the waiting ones, each once.
@MainActor @Test func aNewRequestAfterTheReconnectKeepsTheOrder() async throws {
    let r = Rebuilds()
    defer { r.finish() }
    await r.open(oakGoesOut:false)
    await r.drop(0)
    r.gate.open = true
    await r.reconnect()
    await r.answer(1)
    await r.type(["Write PINE"])
    #expect(r.sent(1) == ["Write OAK","Write PINE"] && r.links[1].creates == 2)
}

// Spoken words after a typed burst. The note lists every typed request, and none is sent as a
// request of its own, then or with the next typed one.
@MainActor @Test(arguments:["types","fails"]) func spokenWordsAfterABurstCarryItInTheNote(then: String) async throws {
    let d = StartDesk(), gate = Gate(), p = d.peer(settle:gate.wait)
    let run = Task { try await p.brain.run {} }
    defer { run.cancel() }
    p.brain.onSpeech = p.loop.onSpeech
    p.brain.onResumeSpeech = {   // As Loop does for a session with a microphone.
        guard p.loop.resume(control:.voice) else { return false }
        p.loop.onResumeSpeech?()
        return true
    }
    d.app.bubble.enter("Write OAK")
    d.up(p)
    p.loop.onReady?()
    await d.drain()
    for request in ["Write PINE","Write BIRCH"] { d.app.bubble.enter(request); await d.drain() }
    p.executor.observe(.init(kind:.mouseMove,time:1))
    #expect(throws:InputFailure.interrupted) { try p.loop.checkInput() }
    gate.open = true
    await d.drain()
    p.fake.stream.yield(Data(#"{"type":"session.input_transcript.delta","delta":"Only the last one"}"#.utf8))
    await d.until { p.fake.rows.contains { $0["takeover"] != nil } }
    await d.drain()
    let note = try #require(p.fake.rows.compactMap { $0["takeover"] as? Object }.last)
    #expect(note["previous_request"] as? String == "Write OAK\nWrite PINE\nWrite BIRCH")
    #expect(note["current_request"] as? String == "Only the last one" && StartDesk.sent(p).isEmpty)
    p.fake.stream.yield(Data(#"{"type":"response.created","response":{"id":"spoken"}}"#.utf8))
    await d.drain()
    if then == "types" {
        d.app.bubble.enter("Write CEDAR")
        await d.until { !StartDesk.sent(p).isEmpty }
        await d.drain()
        #expect(StartDesk.sent(p) == ["Write CEDAR"])
        d.app.stop(control:.menu)
    } else { p.loop.stop("Screen capture ended",failure:SessionIssue.captureStart) }
    d.app.detach()
    #expect(d.app.bubble.draft.isEmpty && !panelText(d.app).contains("OAK"))
}

// The user speaks over a running action while typed requests still wait for their screenshot. The words
// end nothing: the action finishes, the typed requests go out in order, and the words arrive once.
@MainActor @Test func speechOverARunningActionCarriesWaitingRequests() async throws {
    let clock = ManualClock(), fake = OfflineDesktop(), gate = Gate()
    var acting = false, running = true, finished = false
    let brain = LiveBrain(transport:fake,log:fake,settle:gate.wait,capture:fake.shot,execute:{ _,_ in
        acting = true
        while running { try Task.checkCancellation(); await Task.yield() }
        finished = true
        return BatchResult([.ok])
    },confirm:{ _ in false })
    brain.clock = clock
    let p = StartDesk.Peer(fake:fake,executor:TandemInput.Executor(testSink:fake),
                           loop:Loop(executor:TandemInput.Executor(testSink:fake),log:fake),brain:brain)
    let run = Task { try await brain.run {} }
    defer { brain.close(); run.cancel() }
    func until(_ done: () -> Bool) async { for _ in 0..<5000 where !done() { await Task.yield() } }
    gate.open = true
    try await brain.submit("Write ASH")
    fake.stream.yield(Data(#"{"type":"response.created","response":{"id":"ash"}}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"act","call_id":"one","arguments":"{\"frame_id\":\"f_1\",\"commands\":[{\"do\":\"type\",\"text\":\"a\"}]}"}}"#.utf8))
    await until { acting }
    try #require(acting)
    gate.open = false
    let waiting = ["Write OAK","Write PINE"].map { text in Task { try await brain.submit(text) } }
    for _ in 0..<500 { await Task.yield() }
    fake.stream.yield(Data(#"{"type":"session.input_transcript.delta","delta":"Never mind those"}"#.utf8))
    for _ in 0..<500 { await Task.yield() }
    #expect(!finished)
    gate.open = true
    for task in waiting { try await task.value }
    #expect(StartDesk.sent(p) == ["Write ASH","Write OAK","Write PINE"] && !finished)
    running = false
    for _ in 0..<8 { clock.advance(.seconds(1)); for _ in 0..<500 { await Task.yield() } }
    #expect(finished && !fake.rows.contains { $0["type"] as? String == "interrupted_call" })
    #expect(fake.sent.filter { String(describing:$0).contains("Never mind those") }.count == 1)
    try await brain.submit("Write CEDAR")
    #expect(StartDesk.sent(p) == ["Write ASH","Write OAK","Write PINE","Write CEDAR"])
}

// The user speaks while a watch check is between two responses, and the service then falls silent.
// The panel still says it is listening, so a typed request goes straight in, during the screenshot
// that would have handed the spoken words over. The typed request replaces them.
@MainActor @Test func aTypedRequestReplacesAHandoffWaitingForItsScreenshot() async throws {
    let d = StartDesk(), gate = Gate(), p = d.peer(settle:gate.wait)
    p.brain.clock = d.clock
    p.loop.tasksEnabled = true
    p.loop.attachTasks(p.brain)
    p.brain.onAnswer = { p.loop.onAnswer?($0) }
    gate.open = true
    func emit(_ line: String) { p.fake.stream.yield(Data(line.utf8)) }
    func tasks(_ id: String, _ json: String) async {
        emit(#"{"type":"response.created","response":{"id":"\#(id)"}}"#)
        emit(#"{"type":"response.output_item.done","item":{"type":"function_call","call_id":"c\#(id)","name":"tasks","arguments":"\#(json.replacingOccurrences(of:"\"",with:"\\\""))"}}"#)
        emit(#"{"type":"response.completed"}"#)
        await d.drain()
    }
    d.app.bubble.enter("Watch for READY")
    let run = Task { try await p.brain.run { d.up(p); p.loop.onReady?() } }
    emit(#"{"type":"session.started"}"#)
    await d.until { p.fake.creates == 1 }
    await tasks("a",#"{"op":"create","goal":"Watch for READY"}"#)
    await tasks("b",#"{"op":"wait","id":"t1","condition":"READY appears"}"#)
    emit(#"{"type":"response.created","response":{"id":"e"}}"#)
    emit(#"{"type":"response.output_text.done","text":"Watching."}"#)
    emit(#"{"type":"response.completed"}"#)
    await d.drain()
    await p.loop.pump(changed:true,now:d.clock.now)
    try #require(p.brain.hostTurn)
    await tasks("f",#"{"op":"progress","id":"t1","note":"Not yet"}"#)
    // The check's next response has not begun. Live hears words and hands nothing over.
    emit(#"{"type":"session.input_transcript.delta","delta":"Write OLD"}"#)
    await d.drain()
    gate.open = false
    let creates = p.fake.creates
    d.clock.advance(.seconds(4))
    await d.drain()
    d.app.bubble.enter("Write NEW")
    await d.drain()
    #expect(!p.fake.rows.contains { $0["type"] as? String == "typed_steer" })   // It went straight in.
    gate.open = true
    await d.drain()
    #expect(!p.fake.rows.contains { $0["type"] as? String == "voice_handoff" })
    #expect(p.fake.creates == creates + 1 && StartDesk.sent(p) == ["Write NEW"])
    p.fake.close(); d.app.stop(); d.app.detach(); run.cancel()
}
#endif
