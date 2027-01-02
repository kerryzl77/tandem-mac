import ClockSupport
import CoreGraphics
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive

// Refuses a response.create while a call it has begun lacks an output, as the service does.
@MainActor private final class StrictPeer: Brain, SessionLog {
    let (events, stream) = AsyncStream<Data>.makeStream()
    let clock = ManualClock()
    var wire = [String](), begun = Set<String>(), inputs = 0, pictures = 0, refusals = 0
    lazy var live: LiveBrain = {
        let value = LiveBrain(transport:self,log:self,capture:{ [unowned self] in
            pictures += 1
            return (Frame(id:"f\(pictures)",bounds:CGRect(x:0,y:0,width:80,height:80),width:80,height:80),Data([1]),pictures)
        },execute:{ [unowned self] _,_ in inputs += 1; return BatchResult([.ok]) },
           confirm:{ _ in Issue.record("Unexpected review"); return false })
        value.clock = clock
        value.onAnswer = { _ in }
        return value
    }()
    func connect(key:String) async throws {}
    func close() { stream.finish() }
    func safe(_ text:String) -> String { text }
    func write(_ direction:String,_ event:Object) {}
    func send(_ event:Object) throws {
        let item = event["item"] as? Object
        if event["type"] as? String == "response.create" {
            wire.append("create")
            if !begun.isEmpty {
                refusals += 1
                try emit(["type":"error","error":["code":"function_call_outputs_required","message":"Outputs required"]])
            }
        } else if item?["type"] as? String == "function_call_output", let id = item?["call_id"] as? String {
            wire.append(id); begun.remove(id)
        } else { wire.append("message") }
    }
    func emit(_ event:Object) throws { stream.yield(try JSONSerialization.data(withJSONObject:event)) }
    func created(_ id:String) throws { try emit(["type":"response.created","response":["id":id]]) }
    func completed(_ id:String) throws { try emit(["type":"response.completed","response":["id":id]]) }
    func added(_ call:String,_ response:String) throws {
        begun.insert(call)
        try emit(["type":"response.output_item.added","response_id":response,
                  "item":["type":"function_call","call_id":call,"name":"act","status":"in_progress","arguments":""]])
    }
    func done(_ call:String,_ response:String,frame:String? = nil) throws {
        let args = #"{"frame_id":"\#(frame ?? "f\(pictures)")","commands":[{"do":"key","chord":"down"}],"effect":"none"}"#
        try emit(["type":"response.output_item.done","response_id":response,
                  "item":["type":"function_call","call_id":call,"name":"act","arguments":args]])
    }
    func say(_ words:String) throws { try emit(["type":"session.input_transcript.delta","delta":words]) }
    var creates:Int { wire.filter { $0 == "create" }.count }
    func until(_ what:String,_ done:() -> Bool) async throws {
        for _ in 0..<20_000 { if done() { return }; await Task.yield() }
        try #require(done(),Comment(rawValue:what))
    }
    func drain() async { for _ in 0..<2_000 { await Task.yield() } }

    // One edit has run and its follow-up create is out. Then the user speaks and uses the Mac. The use
    // of the Mac retires the follow-up response, which begins afterwards.
    func interruptWork() async throws {
        try emit(["type":"session.started"])
        try await until("ready") { self.live.idle && self.pictures == 1 }
        try await live.submit("Work through the rows.")
        try created("r1"); try added("first","r1"); try done("first","r1"); try completed("r1")
        try await until("first result") { self.creates == 2 }
        try say("Use the other list")
        await drain()
        #expect(creates == 2 && pictures == 3)      // Control: the words alone end and ask nothing.
        try live.pause()
        live.resume()
        try await until("the words are kept") { self.live.speechPending }
        try created("r2")
        await drain()
    }
}

@MainActor @Test(arguments:[1,2]) func lateCallOfARetiredResponseIsAnsweredBeforeTheNextCreate(calls:Int) async throws {
    let peer = StrictPeer(), live = peer.live
    let run = Task { try await live.run {} }
    defer { peer.close(); run.cancel() }
    try await peer.interruptWork()
    let late = (1...calls).map { "late\($0)" }
    for id in late { try peer.added(id,"r2") }
    await peer.drain()
    let before = peer.wire.count
    peer.clock.advance(.seconds(2))
    try await peer.until("recovery frame") { peer.pictures == 4 }
    await peer.drain()
    for id in late { try peer.done(id,"r2") }
    try peer.completed("r2")
    try await peer.until("recovery create") { peer.creates == 3 && late.allSatisfy(peer.wire.contains) }
    await peer.drain()
    #expect(peer.refusals == 0)
    #expect(Array(peer.wire[before...]) == ["message"] + late + ["create"])
    #expect(peer.inputs == 1, "The retired call must not run")
    // The session goes on: the recovery's own response acts once on the new frame.
    try #require(live.link != .down)
    try peer.created("r3"); try peer.added("next","r3"); try peer.done("next","r3"); try peer.completed("r3")
    try await peer.until("next action") { peer.inputs == 2 && peer.creates == 4 }
    #expect(peer.refusals == 0)
    for id in ["first","next"] + late { #expect(peer.wire.filter { $0 == id }.count == 1) }
}

@MainActor @Test(arguments:["completed","silent"]) func aCallThatNeverFinishesReleasesTheCreateOnce(ending:String) async throws {
    let peer = StrictPeer(), live = peer.live
    let run = Task { try await live.run {} }
    defer { peer.close(); run.cancel() }
    try await peer.interruptWork()
    try peer.added("lost","r2")
    await peer.drain()
    peer.clock.advance(.seconds(2))
    try await peer.until("recovery frame") { peer.pictures == 4 }
    await peer.drain()
    #expect(peer.creates == 2)
    peer.begun = []   // The service dropped the unfinished item.
    if ending == "completed" { try peer.completed("r2") } else { peer.clock.advance(.seconds(10)) }
    try await peer.until("released create") { peer.creates == 3 }
    await peer.drain()
    #expect(peer.creates == 3 && peer.inputs == 1 && !peer.wire.contains("lost"))
}

@MainActor @Test func stopWithdrawsAHeldCreate() async throws {
    let peer = StrictPeer(), live = peer.live
    let run = Task { try await live.run {} }
    defer { peer.close(); run.cancel() }
    try await peer.interruptWork()
    try peer.added("late","r2")
    await peer.drain()
    peer.clock.advance(.seconds(2))
    try await peer.until("recovery frame") { peer.pictures == 4 }
    await peer.drain()
    try live.stopTask()
    try peer.done("late","r2"); try peer.completed("r2")
    try await peer.until("late output") { peer.wire.contains("late") }
    await peer.drain()
    #expect(peer.creates == 2 && peer.inputs == 1 && peer.refusals == 0)
    try await live.submit("Open the first row.")
    #expect(peer.creates == 3 && peer.refusals == 0)
}
