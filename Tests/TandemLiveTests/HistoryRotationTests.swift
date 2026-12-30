import ClockSupport
import CoreGraphics
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// Exercise the session and its actual result ledger. The transport accepts messages
// into a local queue, with no server, capture device or desktop writer.
@MainActor private final class HistoryPeer: Brain, SessionLog, EventPoster {
    let (events, stream) = AsyncStream<Data>.makeStream()
    var sent = [Object]()
    var frame = ""
    var responses: Int { sent.filter { $0["type"] as? String == "response.create" }.count }
    var items: [Object] { sent.compactMap { $0["item"] as? Object } }
    func connect(key: String) async throws {}
    func send(_ event: Object) throws { sent.append(event) }
    func close() { stream.finish() }
    func write(_ direction: String, _ event: Object) {}
    func safe(_ text: String) -> String { text }
    func post(_ event: OSEvent) throws { Issue.record("Unexpected desktop input") }
    func emit(_ event: Object) throws { stream.yield(try JSONSerialization.data(withJSONObject:event)) }

    func typeOnce(_ id: String) throws {
        try emit(["type":"response.created","response":["id":id]])
        let args = #"{"frame_id":"\#(frame)","commands":[{"do":"type","text":"ORCHID"}]}"#
        try emit(["type":"response.output_item.done","response_id":id,
                  "item":["type":"function_call","name":"act","call_id":id,"arguments":args]])
        try emit(["type":"response.completed","response":["id":id]])
    }

    func answer(_ id: String) throws {
        try emit(["type":"response.created","response":["id":id]])
        try emit(["type":"response.output_text.done","response_id":id,"text":"Verified"])
        try emit(["type":"response.completed","response":["id":id]])
    }
}

@MainActor private final class HistoryRun {
    let clock = ManualClock()
    let executor = TandemInput.Executor(testSink:HistoryPeer())
    lazy var loop = Loop(executor:executor,log:HistoryPeer())
    var peers = [HistoryPeer]()
    var answers = [String]()
    var brain: LiveBrain!
    var effects = 0, held = 0, frames = 0
    private var run: Task<String, Error>?

    func until(_ what: String, _ ready: () -> Bool) async throws {
        for _ in 0..<20_000 { if ready() { return }; await Task.yield() }
        throw Failure("Did not observe " + what)
    }

    func start() async throws {
        loop.clock = clock
        loop.tasksEnabled = true
        loop.onAnswer = { [weak self] in self?.answers.append($0) }
        run = Task {
            try await loop.sustain(renew:true) { seed in
                let peer = HistoryPeer()
                peers.append(peer)
                let live = LiveBrain(transport:peer,log:peer,capture:{ [unowned self = self] in
                    frames += 1
                    peer.frame = FrameRecord.name(frames)
                    return (Frame(id:peer.frame,bounds:CGRect(x:0,y:0,width:100,height:100),
                                  width:100,height:100),Data([0]),frames)
                },execute:{ [unowned self = self] act, approved in
                    if let refused = loop.guardEffect(act,approved:approved) { held += 1; return refused }
                    effects += 1
                    let result = BatchResult([.ok])
                    loop.effectFinished(result)
                    return result
                },confirm:{ _ in Issue.record("Unexpected approval"); return false })
                brain = live
                live.clock = clock
                loop.attachTasks(live)
                loop.attachRequests(live)
                live.seed = seed ?? []
                if seed != nil { loop.restore(live) }
                defer { live.close() }
                try peer.emit(["type":"session.started"])
                return try await live.run {
                    self.loop.enableTakeover(live,bridge:ToolBridge(executor:self.executor))
                    if seed != nil { self.loop.reconnected() }
                }
            }
        }
        try await until("initial frame") { peers.count == 1 && brain.idle && !peers[0].frame.isEmpty }
    }

    func stop() { loop.stop(control:.button); run?.cancel(); run = nil }

    func fill(to count: Int) throws {
        for _ in brain.history.items..<count {
            try brain.send(["type":"response.item.create","item":["type":"message","role":"user",
                            "content":[["type":"input_text","text":"Earlier progress"]]] as Object])
        }
        try #require(brain.history.items == count)
    }
}

@MainActor @Test func historyRotationIdleWaitsForAnAnswerThenStaysQuiet() async throws {
    let run = HistoryRun()
    defer { run.stop() }
    try await run.start()
    let first = run.peers[0]
    try await run.loop.submit("Check the document")
    try run.fill(to:96)
    run.loop.considerRenewal()
    try #require(run.peers.count == 1 && run.brain.history.due)
    try first.answer("answer")
    try await run.until("settled answer") { run.answers == ["Verified"] && run.brain.settled }
    run.loop.considerRenewal()
    try await run.until("replacement at idle") { run.peers.count == 2 && run.brain.idle && !run.loop.reconnecting }
    let second = run.peers[1]
    #expect(second.frame != first.frame && !second.frame.isEmpty)
    #expect(second.responses == 0 && !run.brain.history.due)
    try await run.loop.submit("Check again")
    try second.answer("next")
    try await run.until("next answer") { run.answers.count == 2 }
    #expect(second.responses == 1 && run.effects == 0)
}

@MainActor @Test(arguments:["initial", "followUp", "spoken", "remote"])
func historyRotationContinuesAnActiveTaskOnce(route: String) async throws {
    let run = HistoryRun()
    defer { run.stop() }
    try await run.start()
    let first = run.peers[0]
    switch route {
    case "initial": try run.brain.text("Write ORCHID once")
    case "spoken":
        try first.emit(["type":"session.input_transcript.delta","delta":"Write ORCHID once"])
        try first.emit(["type":"session.delegation.created","delegation":["response_id":"original"]])
        try await run.until("spoken request") { run.loop.requests == ["Write ORCHID once"] }
    default: try await run.loop.submit("Write ORCHID once")
    }
    try run.fill(to:route == "remote" ? 95 : 111)
    try #require(!run.brain.history.urgent)
    try first.typeOnce("original")
    if route == "remote" {
        try await run.until("result sent") { first.responses == 2 }
        try first.emit(["type":"error","error":["message":"Backend response input history is limited to 128 items and 4194304 UTF-8 bytes per session."]])
        try await run.until("renew or back off") { run.peers.count == 2 || run.clock.waiting(in:.seconds(1)) }
        #expect(!run.clock.waiting(in:.seconds(1)))
        if run.peers.count == 1 { run.clock.advance(.seconds(1)) }
    }
    try await run.until("new connection and one continuation") { run.peers.count == 2 && run.peers[1].responses == 1 }
    let second = run.peers[1]
    #expect(run.effects == 1)
    #expect(first.responses == (route == "remote" ? 2 : route == "spoken" ? 0 : 1))
    #expect(first.items.last?["call_id"] as? String == "original")
    #expect(second.frame != first.frame && !second.frame.isEmpty)
    #expect(second.items.allSatisfy { $0["type"] as? String != "function_call_output" })
    // Even if the new peer asks to repeat the previous edit, it must inspect the result first.
    try second.typeOnce("duplicate")
    try await run.until("duplicate held") { run.held == 1 && second.responses == 2 }
    #expect(run.effects == 1 && run.peers.count == 2)
}

@Test func historyRotationCountsTextInUTF8AndExcludesImages() {
    var h = BackendHistory()
    h.record(["type":"response.create"])
    h.record(["type":"response.item.create","item":["output":"©"]])
    h.record(["type":"response.item.create","item":["content":[["type":"input_text","text":"東"],
                 ["type":"input_image","image_url":"data:image/jpeg;base64,AA=="]]]])
    #expect(h.items == 2 && h.bytes == 5)
    h.record(["type":"response.item.create","item":["output":[["text":String(repeating:"a",count:3*1024*1024-5)]]]])
    #expect(h.due && !h.urgent)
    h.record(["type":"response.item.create","item":["output":String(repeating:"a",count:512*1024)]])
    #expect(h.urgent)
}

@MainActor @Test func resumedRequestsUseOneHistoryItemWithoutDroppingWords() async throws {
    let peer = HistoryPeer()
    let brain = LiveBrain(transport:peer,log:peer,capture:{
        (Frame(id:"frame",bounds:.zero,width:1,height:1),Data([0]),1)
    },execute:{_,_ in BatchResult([])},confirm:{ _ in false })
    let parts = (1...24).map { "Saved task \($0)" }
    brain.seed = parts
    try peer.emit(["type":"session.started"])
    _ = try? await brain.run { brain.close() }
    let saved = peer.items.compactMap { $0["content"] as? [Object] }.filter { $0.first?["text"] as? String == parts.first }
    #expect(saved.count == 1)
    #expect(saved.flatMap { $0 }.compactMap { $0["text"] as? String } == parts)
}

@Test func userFramePressureRotatesBeforeTheIncidentLimit() {
    var history = BackendHistory()
    let frame = ["type":"input_image","image_url":String(repeating:"a", count:215_000)]
    for _ in 1...26 {
        history.record(["type":"response.item.create","item":["type":"function_call_output","output":[frame]] as Object])
    }
    #expect(!history.due)
    for _ in 1...18 {
        history.record(["type":"response.item.create","item":["type":"message","role":"user","content":[frame]] as Object])
    }
    #expect(history.due && history.urgent)
}

@Test func eachPeerOwnsItsAudioClock() throws {
    for request in [Request.text(""), .wav([1,2])] {
        let first = try #require(request.makeDevice())
        let replacement = try #require(request.makeDevice())
        #expect(first !== replacement)
        _ = replacement.startRecording()
        _ = first.terminateDevice()
        #expect(replacement.isRecording)
        _ = replacement.terminateDevice()
    }
    #expect(Request.mic.makeDevice() == nil)
}
