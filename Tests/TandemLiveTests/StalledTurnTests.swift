import ClockSupport
import CoreGraphics
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// Use the production wire format. Each output names its response so the test
// can withhold one completion without conflating the old and new turns.
@MainActor private final class StalledPeer: Brain, SessionLog, EventPoster {
    let (events, stream) = AsyncStream<Data>.makeStream()
    var pictures = 0, creates = 0, completions = 0
    var inputs = [String](), answers = [String](), retired = [String]()
    var interruptions = [String:String]()
    var begun = 0, results = 0, noted = [Int]()       // Which results told the model the number of calls.
    let clock = ManualClock()
    lazy var live = makeLive()

    private func makeLive() -> LiveBrain {
        let value = LiveBrain(transport:self,log:self,capture:{ [unowned self] in
            pictures += 1
            return (Frame(id:frame,bounds:CGRect(x:0,y:0,width:80,height:80),width:80,height:80),
                    Data([UInt8(pictures % 256)]),pictures)
        },execute:{ [unowned self] act,_ in
            inputs.append(act.frame_id)
            return BatchResult([.ok])
        },confirm:{ _ in Issue.record("Unexpected review"); return false })
        value.clock = clock
        value.onAnswer = { [unowned self] in answers.append($0) }
        value.onResponseRetired = { [unowned self] in retired.append($0) }
        return value
    }

    var frame: String { "frame\(pictures)" }
    func connect(key:String) async throws {}
    func close() { stream.finish() }
    func post(_ event:OSEvent) throws { Issue.record("Unexpected desktop input") }
    func safe(_ text:String) -> String { text }
    func send(_ event:Object) throws {
        if event["type"] as? String == "response.create" { creates += 1 }
    }
    func write(_ direction:String,_ event:Object) {
        switch event["type"] as? String {
        case "interrupted_call":
            if let id = event["call_id"] as? String { interruptions[id] = event["reason"] as? String }
        case "response.completed": completions += 1
        case "response.created": begun += 1
        case "result":
            results += 1
            if event["checkpoint"] != nil { noted.append(results) }
        default: break
        }
    }
    func until(_ description:String, at location:SourceLocation = #_sourceLocation,
               _ done:() -> Bool) async throws {
        for _ in 0..<20_000 {
            if done() { return }
            await Task.yield()
        }
        try #require(done(), Comment(rawValue:description),sourceLocation:location)
    }
    func emit(_ event:Object) throws { stream.yield(try JSONSerialization.data(withJSONObject:event)) }
    func begin(_ id:String) throws { try emit(["type":"response.created","response":["id":id]]) }
    func finish(_ id:String) throws {
        try emit(["type":"response.completed","response":["id":id,"usage":Object()] as Object])
    }
    func act(_ id:String) throws {
        try begin(id)
        let args = #"{"frame_id":"\#(frame)","commands":[{"do":"key","chord":"down"}],"effect":"none"}"#
        try emit(["type":"response.output_item.done","response_id":id,
                  "item":["type":"function_call","name":"act","call_id":id,"arguments":args]])
    }
    func step(_ id:String) async throws {
        let count = creates, replies = answers.count
        try act(id)
        try finish(id)
        try await until("post or pause") { self.creates > count || self.answers.count > replies }
    }
    func answer(_ id:String = "answer") throws {
        try begin(id)
        try emit(["type":"response.output_text.done","response_id":id,"text":"Four matches."])
        try finish(id)
    }
}

// A request used to end after this many calls. Now it goes on, and only the user's Stop ends it.
@MainActor private let limit = 144

@MainActor private func reachPause(_ peer:StalledPeer, completion:String, stop:() throws -> Void) async throws {
    let asked = peer.creates
    for i in 1...limit { try await peer.step("prior-\(i)") }
    try #require(peer.inputs.count == limit && peer.answers.isEmpty)
    try await peer.until("previous response consumed") { peer.completions == limit }
    try await peer.step("limit")
    try await peer.until("the next call runs") { peer.creates == asked + limit + 1 && peer.completions == limit + 1 }
    try #require(peer.answers.isEmpty && peer.inputs.count == limit + 1 && peer.interruptions.isEmpty)
    // The service has begun its reply to that call. It ends before the Stop, after it, or never.
    let begun = peer.begun
    try peer.begin("cut")
    try await peer.until("the next response") { peer.begun == begun + 1 }
    if completion == "before" {
        try peer.finish("cut")
        try await peer.until("completion consumed") { peer.completions == limit + 2 }
    }
    try stop()
    try #require(peer.answers == ["Stopped"])
    if completion != "before" { try #require(peer.retired.contains("cut")) }
    if completion == "after" {
        try peer.finish("cut")
        try await peer.until("retired completion discarded") { peer.completions == limit + 2 }
    }
}

@MainActor @Test(arguments:["before","after","never"],
                 ["typedText","typedAction","wordsFirst","delegationFirst","wordsOnly"])
func stalledTurnTakesFreshWork(completion:String, next:String) async throws {
    let peer = StalledPeer(), live = peer.live
    let run = Task { try await live.run {} }
    defer { peer.close(); run.cancel() }
    try peer.emit(["type":"session.started"])
    try await peer.until("ready") { live.idle && peer.pictures == 1 }
    try await live.submit("Advance through the matching rows.")
    try await reachPause(peer,completion:completion) { try live.stopTask() }
    let pictures = peer.pictures
    let words = "Move to the next row."
    let delegation:Object = ["type":"session.delegation.created","delegation":["response_id":"fresh"]]
    switch next {
    case "typedText": try await live.submit("How many matches were there?")
    case "typedAction": try await live.submit(words)
    default:
        if next == "delegationFirst" { try peer.emit(delegation) }
        try peer.emit(["type":"session.input_transcript.delta","delta":words])
        try await peer.until("fresh voice frame") { peer.pictures > pictures && live.currentRequest == words }
        if next == "wordsFirst" { try peer.emit(delegation) }
    }
    try #require(peer.pictures == pictures + 1)
    let fresh = peer.frame
    if next != "typedText" {
        try await peer.step("fresh")
        try #require(peer.inputs.count == limit + 2 && peer.inputs.last == fresh)
        try #require(peer.answers == ["Stopped"])
    }
    try peer.answer()
    try await peer.until("fresh answer and idle") { peer.answers.count >= 2 && live.idle && live.settled }
    #expect(peer.answers == ["Stopped","Four matches."])
    #expect(peer.inputs.count == (next == "typedText" ? limit + 1 : limit + 2))
    #expect(peer.interruptions.isEmpty)
}

@MainActor private final class StalledRun {
    let first = StalledPeer(), second = StalledPeer()
    lazy var executor = TandemInput.Executor(testSink:first)
    lazy var loop = Loop(executor:executor,log:first)
    private var run: Task<String,Error>?

    func start() async throws {
        let first = first, second = second, loop = loop, executor = executor
        loop.clock = first.clock
        loop.tasksEnabled = true
        loop.onAnswer = { _ in }
        run = Task {
            try await loop.sustain(renew:true) { seed in
                let peer = seed == nil ? first : second
                let live = peer.live
                live.seed = seed ?? []
                if seed != nil { loop.restore(live) }
                try peer.emit(["type":"session.started"])
                return try await live.run {
                    loop.enableTakeover(live,bridge:ToolBridge(executor:executor))
                    if seed != nil { loop.reconnected() }
                }
            }
        }
        try await first.until("ready") { first.live.idle && first.pictures == 1 }
    }
    func stop() {
        loop.stop(control:.button)
        first.close()
        second.close()
        run?.cancel()
    }
}

// A physical takeover and quiet recheck are still the original request.
// A new typed instruction on the replacement peer starts its own count.
@MainActor @Test(arguments:["paused","touchAtLoss","touchInGap"],[false,true])
func takeoverBudgetAcrossReconnect(timing:String, fresh:Bool) async throws {
    let rig = StalledRun()
    defer { rig.stop() }
    try await rig.start()
    let first = rig.first, second = rig.second, loop = rig.loop, executor = rig.executor
    var pauses = [String]()
    loop.onPause = { pauses.append($0) }
    try await loop.submit("Advance through the matching rows.")
    // The recheck after the takeover is a call too.
    for i in 1...(limit - 2) { try await first.step("prior-\(i)") }
    try #require(first.inputs.count == limit - 2 && first.answers.isEmpty)
    func touch() { executor.observe(.init(kind:.keyDown,keyCode:7,time:1)) }
    if timing != "touchInGap" { touch() }
    if timing == "paused" {
        #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
        try #require(loop.paused)
    }
    first.close()
    try await first.until("backoff") { first.clock.waiting(in:.seconds(1)) }
    if timing == "touchInGap" { touch() }
    try #require(loop.reconnecting && !loop.resume(control:.quiet))
    first.clock.advance(.seconds(1))
    try await second.until("paused replacement") { !loop.reconnecting && second.live.paused }
    try #require(loop.paused && pauses.count == 1 && second.pictures == 0 && second.inputs.isEmpty)
    try #require(loop.resume(control:.quiet))
    if fresh { try await loop.submit("Move through this different list.") }
    else { try await loop.reassess() }
    try #require(second.pictures == 1 && second.creates == 1)
    let remaining = fresh ? limit : 1
    for i in 1...(remaining + 1) { try await second.step("next-\(i)") }
    // The call past the old limit runs too. The note every 48 calls shows whose count it was.
    #expect(second.answers.isEmpty && second.interruptions.isEmpty && second.inputs.count == remaining + 1)
    #expect(second.noted == (fresh ? [49,97,145] : [2]))
}

// A later timed check works, for another goal and for the one whose last check the user stopped.
@MainActor @Test(arguments:["before","after","never"],[false,true])
func stalledTurnWatch(completion:String, same:Bool) async throws {
    let rig = StalledRun()
    defer { rig.stop() }
    try await rig.start()
    let first = rig.first, loop = rig.loop, clock = first.clock
    let created = loop.board.handle(["op":"create","goal":"Check the list."],turn:.user,request:1)
    let id = try #require((created["task"] as? Object)?["id"] as? String)
    let waiting = loop.board.handle(["op":"wait","id":id,"condition":"The list is ready",
                                     "kind":"timed","check_seconds":20],turn:.user,request:1)
    try #require(waiting["status"] as? String == "ok")
    if same {
        let watch = try #require(loop.board.open.first)
        try #require(try await first.live.wake("Check the list.",revisions:[id:watch.revision]))
    } else {
        try await loop.submit("Advance to the next row in the other list.")
    }
    try await reachPause(first,completion:completion) { try #require(loop.stopTask(control:.button)) }
    if completion == "never" {
        // Late unnamed output still belongs to the abandoned response.
        try first.emit(["type":"response.output_text.done","text":"Old reply"])
        let args = #"{"frame_id":"\#(first.frame)","commands":[{"do":"key","chord":"down"}],"effect":"none"}"#
        try first.emit(["type":"response.output_item.done","item":["type":"function_call",
                       "name":"act","call_id":"late","arguments":args]])
        try await first.until("late call discarded") { first.interruptions["late"] != nil }
    }
    // Checks wait for the user's next request after a Stop. Then they go on.
    try await loop.submit("How many matches were there?")
    try first.answer()
    try await first.until("answered") { first.answers == ["Stopped","Four matches."] && first.live.idle }
    clock.advance(.seconds(20))
    let peer = first
    let before = peer.pictures, start = peer.inputs.count, replies = peer.answers.count
    await loop.pump(changed:false,now:clock.now)
    try #require(peer.live.hostTurn && peer.pictures == before + 1)
    let fresh = peer.frame
    try await peer.step("watch-step")
    try #require(peer.inputs.count == start + 1 && peer.inputs.last == fresh)
    try #require(peer.answers.count == replies)
    try peer.answer("watch-answer")
    try await peer.until("watch answered") { peer.answers.count == replies + 1 }
    #expect(peer.answers.last == "Four matches.")
    try await peer.until("watch idle") { peer.live.idle && peer.live.settled }
    #expect(first.inputs.count == limit + 2 && rig.second.inputs.isEmpty)
}
