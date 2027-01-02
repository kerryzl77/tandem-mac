import Foundation
import Testing
import ClockSupport
@testable import TandemCore
import TandemInput
@testable import TandemLive

// Each fresh frame changes, even when the simulated control has no effect.
@MainActor private final class RepeatPeer: Brain, SessionLog {
    let (events, stream) = AsyncStream<Data>.makeStream()
    var pictures = 0, posted = 0, reviews = 0, calls = 0, creates = 0
    var answers = [String]()
    var next = CommandResult.ok, partial = false
    var still = false, results: [CommandResult]?     // The screen stays the same, or the next batch ends like this.
    var facts = [Int?]()                             // inputs_since_screen_changed in each result.
    var run: Task<String,Error>?
    lazy var live = makeBrain()
    private func makeBrain() -> LiveBrain {
        let brain = LiveBrain(transport:self,log:self,capture:{ [unowned self] in
            pictures += 1
            let frame = Frame(id:"p\(pictures)",bounds:CGRect(x:0,y:0,width:80,height:80),width:80,height:80)
            return (frame,Data([UInt8(pictures % 256)]),still ? 0 : pictures)
        },execute:{ [unowned self] act,approved in
            defer { next = .ok; partial = false }
            if case .scroll = act.commands.first { return BatchResult([.ok]) }
            if let results { self.results = nil; posted += results.filter { $0 == .ok }.count; return BatchResult(results) }
            if next == .ok || partial { posted += 1 }
            return BatchResult(Array(repeating:next,count:act.commands.count))
        },confirm:{ [unowned self] _ in reviews += 1; return true })
        brain.clock = ManualClock()     // The retry after 20 seconds of silence must not run on real time.
        brain.onAnswer = { [unowned self] in answers.append($0) }
        return brain
    }

    func connect(key: String) async throws {}
    func send(_ event:Object) throws { if event["type"] as? String == "response.create" { creates += 1 } }
    func close() { stream.finish(); run?.cancel() }
    func safe(_ text:String) -> String { text }
    func write(_ direction:String,_ event:Object) {
        if event["type"] as? String == "result" { facts.append(event["inputs_since_screen_changed"] as? Int) }
    }
    func emit(_ object:Object) throws { stream.yield(try JSONSerialization.data(withJSONObject:object)) }
    func until(at whereCalled:SourceLocation = #_sourceLocation, _ done:() -> Bool) async throws {
        for _ in 0..<20_000 {
            if done() { return }
            await Task.yield()
        }
        try #require(done(),sourceLocation:whereCalled)
    }
    func start(from previous:RepeatPeer? = nil) async throws {
        if let previous { live.inheritCallBudget(from:previous.live) }
        run = Task { [live] in try await live.run {} }
        try emit(["type":"session.started"])
        try await until { self.pictures > 0 }
        if previous == nil { try await live.submit("Check each item.") }
        else { try live.continueWork() }
    }
    func step(_ command:Object?, effect:String = "none") async throws { try await batch([command].compactMap { $0 },effect:effect) }
    func batch(_ commands:[Object], effect:String = "none") async throws {
        calls += 1
        let before = pictures, replies = answers.count
        let arg:Object = ["frame_id":"p\(pictures)","commands":commands,"effect":effect]
        let args = commands.isEmpty ? "{}" : String(decoding:try JSONSerialization.data(withJSONObject:arg),as:UTF8.self)
        let item:Object = ["type":"function_call","name":commands.isEmpty ? "look" : "act",
                           "arguments":args,"call_id":"i\(calls)"]
        try emit(["type":"response.output_item.done","item":item])
        try emit(["type":"response.completed"])
        try await until { self.pictures > before || self.answers.count > replies }
    }
}

// Until December 31 Tandem paused a request after twelve inputs it could not confirm as progress. It
// stopped real work three times in a day. Now the work goes on and the model reads the count.
@MainActor @Test(arguments:["drift","key","scroll","look","takeover","renew","stale","failed","partial","review"])
func unprovenInputsPause(_ route:String) async throws {
    let first = RepeatPeer(), second = RepeatPeer()
    defer { first.close(); second.close() }
    try await first.start()
    var peer = first
    let key:Object = ["do":"key","chord":"down"]
    for i in 0..<30 {
        if i == 6 {
            switch route {
            case "scroll":
                for _ in 0..<15 { try await peer.step(["do":"scroll","x":1,"y":1,"dy":60]) }
            case "look": try await peer.step(nil)
            case "takeover":
                try peer.live.pause()
                peer.live.resume()
                try await peer.live.reassess()
            case "renew":
                first.close()
                try await second.start(from:first)
                peer = second
            case "stale","failed":
                peer.next = route == "stale" ? .stale : .failed
                try await peer.step(key)
            case "partial":
                peer.next = .failed
                peer.partial = true
            default: break
            }
        }
        // After a reviewed press the next input runs at once. No look is needed in between.
        let click:Object = ["do":"click","x":i + 1,"y":3]
        try await peer.step(route == "drift" || route == "review" ? click : key,
                            effect:route == "review" && i == 11 ? "external" : "none")
    }
    #expect(first.posted + second.posted == 30 && peer.answers.isEmpty)
    #expect(peer.reviews == (route == "review" ? 1 : 0))
}

@MainActor @Test(arguments:["typed","spoken"])
func freshRequestAfterRepeatPause(_ route:String) async throws {
    let peer = RepeatPeer()
    defer { peer.close() }
    try await peer.start()
    let key:Object = ["do":"key","chord":"down"]
    for _ in 0..<13 { try await peer.step(key) }
    try #require(peer.posted == 13 && peer.answers.isEmpty)
    try peer.emit(["type":"response.output_text.done","text":"Thirteen rows down."])
    try peer.emit(["type":"response.completed"])
    try await peer.until { peer.answers.count == 1 }
    let pictures = peer.pictures
    if route == "typed" { try await peer.live.submit("Continue through the list.") }
    else {
        try peer.emit(["type":"session.input_transcript.delta","delta":"Keep going."])
        try await peer.until { peer.live.currentRequest.contains("Keep going") }
        try peer.emit(["type":"session.delegation.created"])
    }
    try await peer.until { peer.pictures > pictures }
    for _ in 0..<13 { try await peer.step(key) }
    #expect(peer.posted == 26 && peer.answers.count == 1)
}

// The same work with or without evidence of an effect. None of it is judged.
@MainActor @Test(arguments:["readBack","sameText","opaque","failed","sameApp","newApp","unreported","twoTexts","unverifiedBatch"])
func distinctWorkNeedsEvidence(_ route:String) async throws {
    let peer = RepeatPeer()
    defer { peer.close() }
    peer.still = route != "readBack"
    try await peer.start()
    let app = ["newApp","sameApp","unreported"].contains(route)
    for i in 0..<20 {
        let edit:Object = app ? ["do":"open_app","name":route == "sameApp" ? "Same" : "App \(i)"]
            : ["do":"type","text":route == "sameText" ? "same" : "row \(i)"]
        let last:Object = ["twoTexts","unverifiedBatch"].contains(route) ? ["do":"type","text":"same"] : ["do":"key","chord":"tab"]
        if route == "failed" { peer.results = [.failed,.skipped] }
        try await peer.batch([edit,last])
    }
    #expect(peer.answers.isEmpty && peer.calls == 20)
    #expect(peer.facts.last == (["readBack","failed"].contains(route) ? .some(nil) : 40))
}

// The count covers what was posted. Waits, scrolls and commands that did not run are left out.
@MainActor @Test(arguments:["double","pair","failedPrefix","type","delay","noEvent"])
func repeatedBatchStopsBeforeOverflow(_ route:String) async throws {
    let peer = RepeatPeer()
    defer { peer.close() }
    peer.still = true
    try await peer.start()
    let key:Object = ["do":"key","chord":"right"]
    for _ in 0..<12 { try await peer.step(key) }
    try #require(peer.facts.last == 12)
    switch route {
    case "double": try await peer.step(["do":"click","x":2,"y":3,"count":2])
    case "pair": try await peer.batch([key,["do":"wait","ms":2],key])
    case "failedPrefix": peer.results = [.ok,.failed]; try await peer.batch([key,key])
    case "type": try await peer.step(["do":"type","text":"new"])
    case "delay": try await peer.batch([["do":"wait","ms":50],["do":"scroll","x":0,"y":0,"dy":30]])
    default: peer.next = .stale; try await peer.step(key)
    }
    #expect(peer.facts.last == 12 + (["double","failedPrefix","type"].contains(route) ? 1 : route == "pair" ? 2 : 0))
    #expect(peer.answers.isEmpty)
    // Something moved on the screen, so the count starts again.
    peer.still = false
    try await peer.step(key)
    #expect(peer.facts.last == .some(nil) && peer.answers.isEmpty)
}

@MainActor @Test(arguments:[0,1,2,3])
func thrownBatchDoesNotLoseInputs(_ activations:Int) async throws {
    let peer = RepeatPeer()
    defer { peer.close() }
    peer.still = true
    try await peer.start()
    let click:Object = ["do":"click","x":2,"y":3]
    for _ in 0..<12 { try await peer.step(click) }
    peer.results = (0..<3).map { $0 < activations ? .ok : $0 == activations ? .failed : .skipped }
    try await peer.batch([click,click,click])
    #expect(peer.facts.last == 12 + activations)
    try await peer.step(click)
    #expect(peer.posted == 13 + activations && peer.answers.isEmpty)
}

@MainActor @Test(arguments:["list","fields","pages","links","compare",
                            "deadKey","clock","counter","pair","stepper","trappedTab","wrap","unread","userMoved"])
func longWorkContinuesAndRepeatsPause(_ route:String) async throws {
    let peer = RepeatPeer()
    defer { peer.close() }
    peer.still = ["deadKey","trappedTab"].contains(route)
    try await peer.start()
    for i in 0..<40 {
        if route == "userMoved" { try peer.live.pause(); peer.live.resume(); try await peer.live.reassess() }
        let command:Object = switch route {
        case "compare": ["do":"open_app","name":["First","Second"][i % 2]]
        case "links": ["do":"click","x":i + 1,"y":3]
        case "counter": ["do":"click","x":5,"y":3]
        case "pair": ["do":"click","x":i % 2 + 5,"y":3]
        case "fields","trappedTab","wrap": ["do":"key","chord":"tab"]
        case "pages": ["do":"key","chord":"pagedown"]
        default: ["do":"key","chord":"down"]
        }
        try await peer.step(command)
    }
    #expect(peer.posted == 40 && peer.answers.isEmpty)
    #expect(peer.facts.last == (peer.still ? 40 : .some(nil)))
}
