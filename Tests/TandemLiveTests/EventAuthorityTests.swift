import Foundation
import Testing
@testable import TandemLive
@testable import TandemCore
import TandemInput
@testable import TandemSession

// Real producer and consumer tasks. Hold the consumer inside review so that a
// terminal transport event or a queued proposal can overtake it. Speech does not.
@MainActor private final class EventWire: Brain, SessionLog {
    // Historical packet replay.
    var legacyActions = true
    let (events, stream) = AsyncStream<Data>.makeStream()
    var link = TransportLink.up
    var rows = [String]()
    var posts = 0
    var frames = 0
    var reviews = 0
    var release = false
    var cancelled = false

    func connect(key: String) async throws {}
    func send(_ event: Object) throws {}
    func close() { stream.finish() }
    func write(_ direction: String, _ event: Object) { rows.append(event["type"] as? String ?? "") }
    var logger: EventLog?
    func safe(_ text: String) -> String { logger?.safe(text) ?? text }
    func emit(_ event: Object) throws { stream.yield(try JSONSerialization.data(withJSONObject:event)) }
    func call(_ id: String, command: String, review: Bool, frame: Int = 1) throws {
        let tag = review ? #","review":"routine_send""# : ""
        let args = #"{"frame_id":"f_\#(frame)","commands":[\#(command)]\#(tag)}"#
        try emit(["type":"response.output_item.done","item":[
            "type":"function_call","name":"act","call_id":id,"arguments":args]])
    }
    func engine() -> LiveBrain {
        let brain = LiveBrain(transport:self,log:self,capture:{
            self.frames += 1
            return (Frame(id:"f_\(self.frames)",bounds:CGRect(x:0,y:0,width:140,height:100),
                          width:140,height:100),Data([1]),self.frames)
        },execute:{ act,_ in
            self.posts += 1
            return BatchResult(Array(repeating:.ok,count:act.commands.count))
        },confirm:{ _ in
            self.reviews += 1
            while !self.release && !Task.isCancelled { await Task.yield() }
            self.cancelled = Task.isCancelled
            return true // Even a late positive callback must not authorize stale work.
        })
        return brain
    }
    // Under the parallel suite the main actor can be occupied for longer
    // than the entire old three-second budget before our first resumption.
    // Bound scheduling turns as in the session harness. No product deadline
    // or expected event changes. Attribute failures to the awaited boundary.
    func until(at caller: SourceLocation = #_sourceLocation,
               _ condition: () -> Bool) async throws {
        for _ in 0..<20_000 {
            if condition() { return }
            await Task.yield()
        }
        try #require(condition(), sourceLocation: caller)
    }
}

private let eventClick = #"{"do":"click","x":30,"y":30}"#

@MainActor @Test(arguments:["stable","down","stream","error","speech","stop","queued"])
func eventPendingAuthority(_ route:String) async throws {
    let wire = EventWire()
    let brain = wire.engine()
    let run = Task { try await brain.run { try brain.text("Send the revised drawing.") } }
    defer { wire.release = true; brain.close(); run.cancel() }
    try wire.emit(["type":"session.started"])
    try wire.call("first",command:eventClick,review:true)
    try await wire.until { wire.reviews == 1 }
    switch route {
    case "down": wire.link = .down
    case "stream": wire.close()
    case "error": try wire.emit(["type":"error","error":["message":"transport failed"]])
    case "speech":
        // The user speaks over the open card. That ends nothing.
        try wire.emit(["type":"session.speech_started","event_id":"interrupt"])
        try wire.emit(["type":"session.input_transcript.delta","delta":"Hold on"])
        try wire.emit(["type":"speech.barrier"])
        try await wire.until { wire.rows.contains("speech.barrier") }
        #expect(!wire.rows.contains("interrupted_call"))
    case "stop": brain.close()
    case "queued":
        try wire.call("queued",command:eventClick,review:false)
        try wire.emit(["type":"queued.barrier"])
        try await wire.until { wire.rows.contains("queued.barrier") }
        wire.link = .down
    default: break
    }
    if route == "error" { try await wire.until { wire.rows.contains("error") } }
    if route == "stream" { try await wire.until { wire.cancelled } }
    wire.release = true
    let runs = ["stable","speech"].contains(route)
    if runs { try await wire.until { wire.posts == 1 } }
    wire.close()
    let result = await run.result
    if ["error","stream","down","queued"].contains(route) {
        guard case .failure(let error) = result else { Issue.record("Lost transport returned success"); return }
        #expect(String(describing:error) == (route == "error" ? "transport failed" : LiveBrain.closedMessage))
    }
    #expect(wire.posts == (runs ? 1 : 0))
    #expect(wire.reviews == 1)
}

@MainActor @Test(arguments:["message","silentButton","shortcut","embeddedReturn","mixed","app","writing","question","scroll","bounded","ordinary"])
func eventDeniedActions(_ path:String) async throws {
    let wire = EventWire()
    let brain = wire.engine()
    wire.release = true
    let unscoped = path != "bounded" && path != "ordinary"
    brain.endOnRefusal = path != "ordinary"
    let prompt = switch path {
    case "message": "Send an email to test@example.com saying hi"
    case "writing","app": "Open Notes and write hello."
    case "question": "Did they pay for the invoice? Just read the screen."
    default: "Show the recent entries."
    }
    let command = switch path {
    case "shortcut": #"{"do":"key","chord":"ctrl+return"}"#
    case "embeddedReturn": #"{"do":"type","text":"draft\n"}"#
    case "mixed": #"{"do":"type","text":"draft"},{"do":"click","x":30,"y":30}"#
    case "app": #"{"do":"open_app","name":"Notes"}"#
    case "writing": #"{"do":"type","text":"hello"}"#
    case "scroll": #"{"do":"scroll","x":31,"y":31,"dy":42}"#
    default: eventClick
    }
    let refused = ["message","silentButton","shortcut","embeddedReturn","mixed"].contains(path)
    try wire.emit(["type":"session.started"])
    if path != "question" {
        try wire.call("proposal",command:command,review:path == "message" || path == "ordinary")
        try wire.emit(["type":"response.completed"])
    }
    try wire.emit(["type":"response.output_text.done","text":"Finished."])
    try wire.emit(["type":"response.completed"])
    wire.close()
    brain.denyUnscopedActions = unscoped
    let result = try await brain.run { try brain.text(prompt) }
    #expect((result == "REFUSED") == refused)
    #expect(wire.posts == ((refused || path == "question") ? 0 : 1))
    #expect(wire.reviews == (path == "ordinary" ? 1 : 0))
}

@MainActor @Test(arguments:[false,true])
func eventFreshAfterDrop(askAgain:Bool) async throws {
    final class NoDesktop: EventPoster {
        func post(_ event:OSEvent) throws { Issue.record("Unexpected desktop event") }
    }
    let old = EventWire(), next = EventWire()
    let first = old.engine(), replacement = next.engine()
    let executor = TandemInput.Executor(testSink:NoDesktop())
    let loop = Loop(executor:executor,log:old)
    var attempts = 0
    let run = Task {
        try await loop.sustain(renew:true) { seed in
            attempts += 1
            guard attempts <= 2 else { throw SessionIssue.toolLimit }
            if seed == nil {
                return try await first.run { try first.text("Send my note.") }
            }
            next.release = true
            try next.emit(["type":"session.started"])
            if askAgain {
                try next.call("new",command:eventClick,review:true)
                try next.emit(["type":"response.completed"])
            }
            try next.emit(["type":"response.output_text.done","text":"Ready."])
            try next.emit(["type":"response.completed"])
            next.close()
            return try await replacement.run {
                try replacement.text(askAgain ? "Go ahead and share the revised note." : "What happened?")
            }
        }
    }
    defer { old.release = true; first.close(); replacement.close(); run.cancel() }
    try old.emit(["type":"session.started"])
    try old.call("obsolete",command:eventClick,review:true)
    try await old.until { old.reviews == 1 }
    old.close()
    try await old.until { old.cancelled }
    let answer = try await run.value
    #expect(answer == "Ready." && attempts == 2)
    #expect(old.cancelled && old.posts == 0 && old.reviews == 1)
    #expect(next.reviews == (askAgain ? 1 : 0))
    #expect(next.posts == (askAgain ? 1 : 0))
    #expect(executor.heldCount == 0)
}

@MainActor @Test(arguments:["risk-assessment","task-management","desk-reservation","disk-encryption","sk-test12345678","literal-private-value","ordinary"])
func eventReviewRedaction(_ body:String) async throws {
    final class Sink: EventPoster {
        func post(_ event: OSEvent) throws { Issue.record("Unexpected desktop input") }
    }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:url) }
    let wire = EventWire()
    wire.logger = try EventLog(url:url,secret:"literal-private-value")
    let sensitive = body == "sk-test12345678" || body == "literal-private-value"
    let executor = TandemInput.Executor(testSink:Sink())
    let loop = Loop(executor:executor,log:wire)
    loop.tasksEnabled = true
    loop.describeConfirmation = true
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:executor,layout:{[screen]},front:{1},appName:{"Chat"},
        targetAt:{ _ in ClickTarget(app:"Chat",window:"Chat",role:"AXButton",label:"Send",windowID:1) },
        messageField:{ _ in true },focus:{ ("AXTextArea","Message Robin","Chat") },
        draft:{body})
    var timers = [Int]()
    let live = LiveBrain(transport:wire,log:wire,capture:{
        wire.frames += 1
        let id = "f_\(wire.frames)"
        bridge.record(id:id,mapping:Mapping(shotW:100,shotH:100,display:screen))
        return (Frame(id:id,bounds:CGRect(x:0,y:0,width:100,height:100),width:100,height:100),Data([1]),wire.frames)
    },execute:{ _,approved in
        if approved { wire.posts += 1 }
        return BatchResult([.ok])
    },review:{ pending in
        await loop.review(pending,bridge:bridge,denyRisky:false) { _ in
            timers.append(loop.timedReview ? loop.reviewSeconds : 0)
            return true
        }
    })
    loop.attachTasks(live)
    loop.attachRequests(live)
    let run = Task {
        try await live.run {
            loop.enableTakeover(live,bridge:bridge)
            try await loop.submit("Send the current draft to Robin.")
        }
    }
    defer { loop.stop(); live.close(); run.cancel() }
    try wire.emit(["type":"session.started"])
    try await wire.until { wire.frames >= 2 }
    let args = #"{"frame_id":"f_\#(wire.frames)","commands":[\#(eventClick)],"review":"routine_send","send":{"authority":"ordinary","kind":"message","recipient":"Robin","body":"\#(body)"}}"#
    try wire.emit(["type":"response.output_item.done","item":["type":"function_call","name":"act","call_id":"send","arguments":args]])
    let prior = wire.frames
    try await wire.until { wire.frames > prior }
    #expect(!live.refusedCurrent)
    // Swift judges no text. Every one of them gets the ordinary card and its five seconds.
    #expect(wire.posts == 1 && timers == [5] && !live.withheldCurrent)
    // A key never reaches the log on disk.
    #expect(wire.safe(body).contains(body) != sensitive)
}

// Every tool result already says how its step ended. Whatever came before, the first answer stands.
@MainActor @Test(arguments:["info","card","failure","unstable","reviewed","failedTool","laterInfo"])
func eventMixedProgress(_ path:String) async throws {
    let wire = EventWire()
    var answers = [String](), stable = true
    let result:CommandResult = ["failure","reviewed"].contains(path) ? .failed : .ok
    let brain = LiveBrain(transport:wire,log:wire,settle:{ stable },capture:{
        wire.frames += 1
        return (Frame(id:"f_\(wire.frames)",bounds:CGRect(x:0,y:0,width:100,height:100),width:100,height:100),Data([1]),wire.frames)
    },execute:{ _,_ in BatchResult([result]) },confirm:{ _ in true })
    brain.onAnswer = { answers.append($0) }
    let run = Task { try await brain.run { try brain.text("Do one step.") } }
    defer { brain.close(); run.cancel() }
    try wire.emit(["type":"session.started"])
    stable = path != "unstable"
    func tool(_ name:String) throws {
        try wire.emit(["type":"response.output_item.done","item":["type":"function_call","name":name,"call_id":name,"arguments":"{}"]])
    }
    if ["info","card","failedTool","laterInfo"].contains(path) {
        brain.appTools = ["show_text","tasks"]
        brain.appTool = { name,_,_ in name == "show_text" ? ["status":"ok","cards":[Object]()] : ["status":path == "failedTool" ? "failed" : "ok"] }
        if path == "card" || path == "laterInfo" { try tool("show_text") }
        if path != "card" { try tool("tasks") }
    } else { try wire.call("step",command:eventClick,review:path == "reviewed") }
    try wire.emit(["type":"response.completed"])
    if ["failure","unstable","reviewed"].contains(path) { try await wire.until { wire.frames >= 2 } }
    try wire.emit(["type":"response.output_text.done","text":"That step is reported above."])
    try wire.emit(["type":"response.completed"])
    try await wire.until { !answers.isEmpty || wire.rows.contains("completion_rejected") }
    #expect(answers == ["That step is reported above."] && !wire.rows.contains("completion_rejected"))
}

// A sound or words over a running action end nothing. Only words that Live delegates open a new request,
// and with it the No to the earlier one is over.
@MainActor @Test(arguments:["words","markerThenWords","markerPunctuation","marker","punctuation","sameTurn"])
func eventRefusalThenSpeech(_ path:String) async throws {
    let wire = EventWire()
    var started = false
    let brain = LiveBrain(transport:wire,log:wire,capture:{
        wire.frames += 1
        return (Frame(id:"f_\(wire.frames)",bounds:CGRect(x:0,y:0,width:100,height:100),width:100,height:100),Data([1]),wire.frames)
    },execute:{ _,approved in
        if approved { wire.posts += 1 }
        else {
            started = true
            while !Task.isCancelled && !wire.release { await Task.yield() }
        }
        return BatchResult([.ok])
    },confirm:{ _ in
        wire.reviews += 1
        return wire.reviews > 1
    })
    let run = Task { try await brain.run { try brain.text("Ask about sharing, then open my other note.") } }
    defer { wire.release = true; brain.close(); run.cancel() }
    try wire.emit(["type":"session.started"])
    try wire.call("declined",command:eventClick,review:true)
    try await wire.until { brain.refusedCurrent && wire.frames >= 2 }
    try wire.call("open",command:#"{"do":"open_app","name":"Notes"}"#,review:false,frame:wire.frames)
    try await wire.until { started }
    if path.hasPrefix("marker") {
        try wire.emit(["type":"session.speech_started","event_id":"spoken"])
        try wire.emit(["type":"sound.barrier"])
        try await wire.until { wire.rows.contains("sound.barrier") }
    }
    if path == "words" || path == "markerThenWords" {
        try wire.emit(["type":"session.input_transcript.delta","delta":"Send the updated version to Morgan."])
        try wire.emit(["type":"session.delegation.created","delegation":["response_id":"revised"]])
        try wire.emit(["type":"response.created","response":["id":"revised"]])
        try wire.emit(["type":"words.barrier"])
        try await wire.until { wire.rows.contains("words.barrier") }
        #expect(!wire.rows.contains("interrupted_call"))
        let frames = wire.frames
        wire.release = true                     // The action finishes and returns its picture.
        try await wire.until { wire.frames > frames }
        try wire.call("revised",command:eventClick,review:true,frame:wire.frames)
        try await wire.until { wire.rows.filter { $0 == "decision" }.count == 2 }
        #expect(!brain.refusedCurrent)
        #expect(wire.reviews == 2)
        #expect(wire.posts == 1)
    } else {
        if path == "punctuation" || path == "markerPunctuation" { try wire.emit(["type":"session.input_transcript.delta","delta":"..."]) }
        wire.release = true
        try wire.emit(["type":"end.barrier"])
        try await wire.until { wire.rows.contains("end.barrier") }
        #expect(!wire.rows.contains("interrupted_call"))
        #expect(brain.refusedCurrent && wire.reviews == 1 && wire.posts == 0)
    }
}

@Test(arguments:["stale","skipped","partial","failed","posted","prior"])
func reviewedResultPreservesWhatRan(_ path:String) {
    var progress = Progress()
    let input = Act(frameID:"f",commands:[.key(["return"])])
    if path == "prior" {
        progress.observe(BatchResult([.failed]),act:input,frame:"earlier",stable:true,approved:true)
    }
    var result = BatchResult([.stale])
    if path == "skipped" { result = BatchResult([.skipped]) }
    if path == "failed" { result = BatchResult([.failed]) }
    if path == "partial" { result = BatchResult([.ok,.stale]) }
    if path == "posted" { result.posted_characters = 2 }
    progress.observe(result,act:input,frame:"next",stable:true,approved:true)
    // The app's own sentence about a later refused action still says what may have run.
    let ran = progress.reviewed.earlier(0)?.contains("may have run") == true
    #expect(ran == ["failed","posted","prior"].contains(path))
    #expect((progress.reviewed.earlier(0)?.contains("ran in part") == true) == (path == "partial"))
    progress.observe(BatchResult([]),act:nil,frame:"inspect",stable:true,look:true)
    #expect((progress.reviewed.earlier(0)?.contains("may have run") == true) == ran)
}
