import ApplicationServices
import ClockSupport
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// The production path from a wire call to a posted press: LiveBrain, Loop, Bridge and Executor.
// Only the screen and its controls are simulated.
@MainActor private final class LimitPeer: Brain, SessionLog {
    let (events, stream) = AsyncStream<Data>.makeStream()
    var sent = [Object](), rows = [Object](), frames = 0
    func connect(key: String) async throws {}
    func close() { stream.finish() }
    func safe(_ text: String) -> String { text }
    func send(_ event: Object) throws { sent.append(event) }
    func write(_ direction: String, _ event: Object) { rows.append(event) }
    func emit(_ event: Object) { stream.yield(try! JSONSerialization.data(withJSONObject:event)) }
    func count(_ type: String) -> Int { rows.filter { $0["type"] as? String == type }.count }
}

@MainActor private final class LimitRun: EventPoster {
    struct Control { let element: AXUIElement; var bounds: CGRect; var label: String }
    let screen = DisplayGeometry(id:3,x:0,y:0,widthPt:400,heightPt:300,scale:1)
    let clock = ManualClock()
    var controls = [Control](), pressable = true, sendAt: CGPoint?
    var field = false           // The click lands in a text field instead of on a button.
    var presses = 0, answers = [String](), cards = [Bool](), choices = [Bool]()
    var peers = [LimitPeer](), brains = [LiveBrain](), bridges = [ToolBridge]()
    var beforePress: ((ToolBridge) -> Void)?, duringCard: (() -> Void)?
    var timed = [Bool](), oneConnection = false      // A five-second card, or Yes and No.
    var failRelease = false, still = false
    var sendLabel = "Send"
    private var steps = 0, session: Task<String,Error>?
    var longCalls = 0, posted = [String]()
    lazy var executor = TandemInput.Executor(testSink:self)
    lazy var loop = Loop(executor:executor,log:peers[0])
    var peer: LimitPeer { peers.last! }
    var brain: LiveBrain { brains.last! }
    var bridge: ToolBridge { bridges.last! }

    func post(_ event: OSEvent) throws {
        if event.kind == .mouseDown || event.kind == .keyDown { presses += 1; posted.append(event.kind == .mouseDown ? "click" : event.text ?? event.key ?? "") }
        if event.kind == .mouseUp, failRelease { failRelease = false; throw InputFailure.unavailable("The press was cut off.") }
    }

    // Rows of buttons. Element identities differ. The process and the window are the same.
    func grid(_ count: Int) {
        controls = (0..<count).map { i in
            Control(element:AXUIElementCreateApplication(pid_t(900 + i)),
                    bounds:CGRect(x:10 + 30 * (i % 10),y:10 + 30 * (i / 10),width:20,height:20),label:"Item \(i)")
        }
    }
    private func hit(_ point: CGPoint) -> Control? { controls.first { $0.bounds.contains(point) } }

    private func connect(_ seed: [String]?) -> (LimitPeer,LiveBrain,ToolBridge) {
        let peer = peers.count == brains.count ? LimitPeer() : peers[0]
        if peers.count == brains.count { peers.append(peer) }
        let bridge = ToolBridge(executor:executor,layout:{ [screen] in [screen] },front:{ 77 },appName:{ "Studio" },
            targetAt:{ [unowned self] point in
                var target = ClickTarget(app:"Studio",window:"Room",role:field ? "AXTextArea" : "AXButton",
                                         label:point == sendAt ? sendLabel : hit(point)?.label ?? "",windowID:4)
                target.ownerPID = 77
                return target
            },messageField:{ _ in false },focus:{ ("AXWindow","","Room") },draft:{ nil })
        let live = LiveBrain(transport:peer,log:peer,capture:{ [unowned self] in
            peer.frames += 1
            let id = "f_\(peer.frames)"
            bridge.record(FrameRecord(id:id,mapping:Mapping(shotW:400,shotH:300,display:screen),layout:[screen]))
            return (Frame(id:id,bounds:CGRect(x:0,y:0,width:400,height:300),width:400,height:300),
                    Data([UInt8(peer.frames % 256)]),still ? 0 : peer.frames)
        },execute:{ [unowned self] act,approved in
            if let held = loop.guardEffect(act,approved:approved) { return held }
            if approved { beforePress?(bridge) }
            let result = await bridge.run(act,confirmed:approved)
            loop.effectFinished(result)
            return result
        },review:{ [unowned self] raw in
            await loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned self] _ in
                let yes = choices.isEmpty ? true : choices.removeFirst()
                cards.append(yes)
                timed.append(loop.timedReview)
                duringCard?()
                loop.reviewSource = "button"
                return yes
            }(raw)
        })
        live.clock = clock
        live.seed = seed ?? []
        brains.append(live)
        bridges.append(bridge)
        return (peer,live,bridge)
    }

    func start() async throws {
        peers = [LimitPeer()]
        loop.clock = clock
        loop.tasksEnabled = true
        loop.describeConfirmation = true
        loop.onPause = { _ in }
        loop.onAnswer = { [unowned self] in answers.append($0) }
        session = Task { [unowned self] in
            try await loop.sustain(renew:true) { [unowned self] seed in
                let (peer,live,bridge) = connect(seed)
                loop.attachTasks(live)
                loop.attachRequests(live)
                if oneConnection { live.rotateHistory = false }
                if seed != nil { loop.restore(live) }
                peer.emit(["type":"session.started"])
                return try await live.run { [unowned self] in
                    loop.enableTakeover(live,bridge:bridge)
                    if seed != nil { loop.reconnected() }
                }
            }
        }
        try await until("ready") { !self.brains.isEmpty && self.brain.idle && self.peer.frames == 1 }
    }
    func stop() { loop.stop(control:.button); peers.forEach { $0.close() }; session?.cancel() }
    func until(_ what: String, at place: SourceLocation = #_sourceLocation, _ done: () -> Bool) async throws {
        for _ in 0..<40_000 { if done() { return }; await Task.yield() }
        // Reading a field again takes real time.
        for _ in 0..<200 { if done() { return }; try await Task.sleep(for:.milliseconds(5)) }
        try #require(done(),Comment(rawValue:what),sourceLocation:place)
    }
    // Sends one tool call and returns when its result or the pause has gone out.
    func call(_ name: String, _ arguments: Object) async throws {
        steps += 1
        let id = "s\(steps)", peer = peer, replies = answers.count, creates = peer.creates
        peer.emit(["type":"response.created","response":["id":id]])
        peer.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":name,"call_id":id,
                   "arguments":String(decoding:try JSONSerialization.data(withJSONObject:arguments),as:UTF8.self)] as Object])
        peer.emit(["type":"response.completed","response":["id":id,"usage":Object()] as Object])
        try await until("result of \(id)") { peer.creates > creates || self.answers.count > replies }
        for _ in 0..<200 { await Task.yield() }
    }
    func act(_ commands: [Object], _ effect: String = "none", frame: String? = nil) async throws {
        try await call("act",["frame_id":frame ?? "f_\(peer.frames)","commands":commands,"effect":effect])
    }
    func click(_ index: Int, dx: CGFloat = 0) async throws {
        let box = controls[index].bounds
        try await act([["do":"click","x":Int(box.minX + 2 + dx),"y":Int(box.minY + 5)]])
    }
    func look() async throws { try await call("look",Object()) }
    func send(x: Int = 380, y: Int = 280) async throws {
        sendAt = CGPoint(x:x,y:y)
        try await act([["do":"click","x":x,"y":y]],"external")
    }
    // One reply. A completion check asks for a second one, which is not sent here.
    func reply(_ text: String) async throws {
        steps += 1
        let id = "a\(steps)", replies = answers.count, checks = peer.count("completion_rejected"), peer = peer
        peer.emit(["type":"response.created","response":["id":id]])
        peer.emit(["type":"response.output_text.done","response_id":id,"text":text])
        peer.emit(["type":"response.completed","response":["id":id,"usage":Object()] as Object])
        try await until("reply") { self.answers.count > replies || peer.count("completion_rejected") > checks }
        for _ in 0..<200 { await Task.yield() }
    }
    func drop() async throws {
        let count = brains.count
        peer.close()
        try await until("backoff") { self.clock.waiting(in:.seconds(1)) }
        clock.advance(.seconds(1))
        try await until("replacement") { self.brains.count > count && !self.loop.reconnecting }
    }
    var unchanged: Int? { peer.rows.last { $0["type"] as? String == "result" }?["inputs_since_screen_changed"] as? Int }
}
private extension LimitPeer {
    var creates: Int { sent.filter { $0["type"] as? String == "response.create" }.count }
}

// Long real work: a field that publishes its text a moment late, or one app after another.
@MainActor @Test(arguments:["slowField","openedApp"])
func independentEvidenceIsProgress(route: String) async throws {
    let t = LimitRun()
    defer { t.stop() }
    t.grid(4)
    try await t.start()
    try await t.loop.submit("Fill in every row.")
    var reads = 0
    t.bridge.insertionCheck = { _ in reads = 0; return { reads += 1; return reads > 1 } }
    for i in 0..<20 {
        if route == "slowField" {
            try await t.act([["do":"type","text":"Row \(i)"],["do":"key","chord":"tab"]])
            try #require(t.answers.isEmpty,"paused at step \(i + 1) after \(t.presses) presses")
        } else {
            // Launching needs a desktop, so the launch fails here. The clicks around it go on.
            try await t.click(i % 4)
            try #require(t.answers.isEmpty,"paused at step \(i + 1) after \(t.presses) presses")
        }
    }
    try await t.reply("Done.")
    try await t.loop.submit("Now tick one item.")
    let before = t.presses
    try await t.click(3)
    #expect(t.presses == before + 1 && t.answers == ["Done."])
}

// Input that moves nothing on the screen used to stop the request at the thirteenth press. Now every
// press runs and the result says how many there were since the screen last changed.
@MainActor @Test(arguments:["thirteenButtons","dead","drift","noControl","arrows","alternating","sameText","unread"])
func inputWithoutEvidencePausesAtTwelve(route: String) async throws {
    let t = LimitRun()
    defer { t.stop() }
    t.grid(route == "noControl" ? 0 : 20)
    t.still = true
    try await t.start()
    try await t.loop.submit("Work through the page.")
    t.bridge.insertionCheck = { _ in { route != "unread" } }
    for i in 0..<13 {
        switch route {
        case "thirteenButtons": try await t.click(i)
        case "drift": try await t.click(0,dx:CGFloat(i))
        case "noControl": try await t.act([["do":"click","x":20 + 7 * i,"y":90 + i]])
        case "arrows": try await t.act([["do":"key","chord":"down"]])
        case "alternating": try await t.click(i % 2)
        case "sameText","unread": try await t.act([["do":"type","text":route == "unread" ? "Row \(i)" : "Same"]])
        default: try await t.click(0)
        }
    }
    #expect(t.answers.isEmpty && t.unchanged == 13)
    let before = t.presses
    t.still = false
    t.grid(4)
    try await t.click(3)
    #expect(t.presses == before + 1 && t.unchanged == nil)
    // The next task starts at once.
    try await t.reply("Done.")
    try await t.loop.submit("Now tick one item.")
    try await t.click(2)
    #expect(t.presses == before + 2 && t.answers == ["Done."])
}

// A reviewed press after twelve inputs gets its card, and the next input needs no look first.
@MainActor @Test func aReviewedPressDoesNotPassTheLimit() async throws {
    let t = LimitRun()
    defer { t.stop() }
    t.grid(2)
    try await t.start()
    try await t.loop.submit("Set it to twelve, then press Send.")
    for _ in 0..<12 { try await t.click(0) }
    try #require(t.presses == 12 && t.answers.isEmpty)
    try await t.send()
    #expect(t.cards == [true] && t.presses == 13)
    try await t.click(1)
    #expect(t.presses == 14 && t.answers.isEmpty)
}

// The whole path with one declared press, alone or after a wait or text in the same batch. A click into a text field
// leads up to it. What follows a press in the batch does not run, and the result says so.
@MainActor @Test(arguments:["alone","afterWait","afterText","inField","onButton","twoClicks","twoReturns"])
func aDeclaredBatchGetsItsCardOnTheFirstProposal(route: String) async throws {
    let t = LimitRun()
    defer { t.stop() }
    t.grid(2)
    try await t.start()
    try await t.loop.submit("Send it.")
    t.sendAt = CGPoint(x:380,y:280)
    t.field = route == "inField"
    let click: Object = ["do":"click","x":380,"y":280]
    switch route {
    case "alone": try await t.act([click],"external")
    case "afterWait": try await t.act([["do":"wait","ms":1],click],"external")
    case "inField","onButton": try await t.act([click,["do":"type","text":"hi"],["do":"key","chord":"return"]],"external")
    case "twoClicks": try await t.act([click,["do":"wait","ms":1],click],"external")
    case "twoReturns": try await t.act([["do":"key","chord":"return"],["do":"key","chord":"return"]],"external")
    default: try await t.act([["do":"type","text":"hi"],["do":"key","chord":"return"]],"external")
    }
    let last = t.peer.rows.last { $0["type"] as? String == "result" } ?? [:]
    let presses = ["afterText":3,"inField":4][route] ?? 1
    #expect(t.cards == [true] && t.presses == presses,"\(last["results"] ?? "") \(last["note"] ?? "")")
    let left = route.hasPrefix("two") || route == "onButton"
    #expect("\(last["results"] ?? "")".contains("skipped") == left)
    #expect((last["note"] as? String ?? "").contains("The rest of the batch did not run") == left)
}

// Owner, 11:01: Return and then a click run in the model's order. Ordinary work needs no card. A send
// gets one card and one press, and a payment or deletion gets Yes or No.
@MainActor @Test(arguments:["return","break","send","payment","deletion"])
func aClickAfterReturnRuns(route: String) async throws {
    let t = LimitRun()
    defer { t.stop() }
    t.grid(2)
    try await t.start()
    try await t.loop.submit("Finish the row and open the next one.")
    let click: Object = ["do":"click","x":15,"y":15], key: Object = ["do":"key","chord":"return"]
    try await t.act([route == "break" ? ["do":"type","text":"a\nb"] : key,click],
                    ["send":"external","payment":"payment","deletion":"deletion"][route] ?? "none")
    let last = t.peer.rows.last { $0["type"] as? String == "result" } ?? [:], results = "\(last["results"] ?? "")"
    if route == "return" || route == "break" {
        #expect(t.cards.isEmpty && !results.contains("invalid") && !results.contains("skipped"),"\(results) \(last["note"] ?? "")")
        #expect(t.posted.last == "click" && t.posted.filter { $0 == "click" }.count == 1,"\(t.posted)")
        #expect(t.posted.dropLast().filter { $0 == "return" || $0 == "\n" }.count == 1,"\(t.posted)")
    } else {
        #expect(t.cards == [true] && t.timed == [route == "send"] && t.posted == ["return"],"\(t.posted) \(results)")
        #expect(results.contains("skipped"))
    }
}

// The text beside a card's result follows from what ran, not from the Yes.
@MainActor @Test(arguments:["ran","part","nothing","unknown"])
func aCardSaysWhatReallyHappened(route: String) async throws {
    let t = LimitRun()
    defer { t.stop() }
    t.grid(2)
    try await t.start()
    try await t.loop.submit("Send it.")
    t.sendAt = CGPoint(x:380,y:280)
    let click: Object = ["do":"click","x":380,"y":280]
    t.failRelease = route == "part" || route == "unknown"
    t.beforePress = route == "nothing" ? { $0.requireNewFrame() } : nil
    try await t.act(route == "part" ? [["do":"wait","ms":1],["do":"wait","ms":1],click] : [click],"external")
    let last = t.peer.rows.last { $0["type"] as? String == "result" } ?? [:], said = last["next_step"] as? String
    #expect(said?.contains(["ran":"ran once","part":"2 of 3 commands","nothing":"posted no input","unknown":"is unknown"][route]!) == true,"\(said ?? "")")
    #expect(said?.contains("ran once") == (route == "ran") && t.presses == (route == "nothing" ? 0 : 1))
}

// Newer pictures do not age an older one. The first of 201 still works.
@MainActor @Test func theFirstOfManyPicturesStillWorks() async throws {
    let t = LimitRun()
    defer { t.stop() }
    t.grid(2)
    try await t.start()
    let first = t.peer.frames
    for i in 1...200 {
        try #require(try await t.brain.wake("Timed check \(i)."))
        if i < 200 { try await t.reply("Nothing yet.") }
    }
    try #require(t.peer.frames == first + 200 && t.presses == 0)
    // The result fills the service's history, so its connection is replaced right after it.
    let line = t.peer
    line.emit(["type":"response.created","response":["id":"late"]])
    line.emit(["type":"response.output_item.done","response_id":"late","item":["type":"function_call","name":"act","call_id":"late",
               "arguments":#"{"frame_id":"f_\#(first)","commands":[{"do":"click","x":15,"y":15}],"effect":"none"}"#] as Object])
    line.emit(["type":"response.completed","response":["id":"late","usage":Object()] as Object])
    try await t.until("result") { line.count("result") == 1 }
    #expect("\(line.rows.last { $0["type"] as? String == "result" }?["results"] ?? "")".contains("succeeded"))
    #expect(t.presses == 1 && line.count("stale_frame") == 0)
}

// A picture from before a takeover: nothing runs, nothing is replayed, and the model gets a current one.
@MainActor @Test func anOldPictureComesBackWithACurrentOne() async throws {
    let t = LimitRun()
    defer { t.stop() }
    t.grid(4)
    try await t.start()
    try await t.loop.submit("Tick two items.")
    try await t.click(0)
    let old = "f_\(t.peer.frames)", steps: [Object] = [["do":"click","x":45,"y":15],["do":"key","chord":"tab"]]
    t.executor.observe(.init(kind:.mouseMove,time:1))
    #expect(throws:InputFailure.interrupted) { try t.loop.checkInput() }
    try #require(t.loop.resume(control:.quiet))
    try await t.loop.reassess()
    // The reply that the takeover cut off still ends.
    t.peer.emit(["type":"response.created","response":["id":"cut"]])
    t.peer.emit(["type":"response.completed","response":["id":"cut","usage":Object()] as Object])
    let frames = t.peer.frames
    try await t.act(steps,frame:old)
    let last = t.peer.rows.last { $0["type"] as? String == "result" } ?? [:], states = "\(last["results"] ?? "")"
    #expect(states.components(separatedBy:"stale_context").count == 3 && t.presses == 1)
    #expect(last["frame_id"] as? String == "f_\(frames + 1)" && last["frame_id"] as? String != old)
    try await t.act(steps)
    #expect(t.presses == 3)
}

// One record per reviewed action. It feeds the completion check and the app's own sentence.
@MainActor @Test(arguments:["ran","skippedOnly","skippedThenRan","uncertain","uncertainThenRan","uncertainThenTakeover",
                            "no","ranThenNo","ranDropNo","uncertainThenNo","ranThenHold",
                            "ranThenRepeat","ranThenNearby","ranScrollRepeat"])
func reviewedActionsAreReportedAsTheyEnded(route: String) async throws {
    let t = LimitRun()
    defer { t.stop() }
    t.grid(4)
    try await t.start()
    // An earlier request with its own approved action. None of it may leak into the next one.
    try await t.loop.submit("Press Archive.")
    t.sendLabel = "Archive"
    try await t.send(x:300,y:250)
    try await t.look()
    try await t.reply("Archived.")
    try #require(t.answers == ["Archived."] && t.presses == 1)

    try await t.loop.submit("Press Share, then Send.")
    func press(_ label: String, _ ending: String, x: Int) async throws {
        t.sendLabel = label
        t.choices = [ending != "no"]
        t.beforePress = ending == "skipped" ? { $0.requireNewFrame() } : nil
        // The press lands, and the batch ends before it is known to have finished.
        t.failRelease = ending == "uncertain"
        t.duringCard = ending == "hold" ? { t.sendLabel = "Changed" } : nil
        try await t.send(x:x)
        (t.beforePress,t.duringCard) = (nil,nil)
        if ending != "no" { try await t.look() }
    }
    let first = route == "no" ? "" : route.hasPrefix("skipped") ? "skipped" : route.hasPrefix("uncertain") ? "uncertain" : "ran"
    if !first.isEmpty { try await press("Share",first,x:320) }
    let posted = t.presses
    #expect(posted == (first == "ran" || first == "uncertain" ? 2 : 1))
    if route == "ranDropNo" { try await t.drop() }
    if route == "uncertainThenTakeover" {
        t.executor.observe(.init(kind:.mouseMove,time:1))
        #expect(throws:InputFailure.interrupted) { try t.loop.checkInput() }
        try #require(t.loop.resume(control:.quiet))
        try await t.loop.reassess()
        // The reply that the takeover cut off still ends. It belongs to nobody.
        t.peer.emit(["type":"response.created","response":["id":"cut"]])
        t.peer.emit(["type":"response.completed","response":["id":"cut","usage":Object()] as Object])
    }
    if route.hasSuffix("ThenRan") { try await press("Send","ran",x:380) }
    if route.lowercased().hasSuffix("no") { try await press("Send","no",x:380) }
    if route.hasSuffix("ThenHold") { try await press("Send","hold",x:380) }
    if route == "ranScrollRepeat" { try await t.act([["do":"scroll","x":50,"y":50,"dy":60]]) }
    if route.hasSuffix("Repeat") || route.hasSuffix("Nearby") {
        let cards = t.cards.count
        try await press("Share","ran",x:route.hasSuffix("Nearby") ? 322 : 320)
        #expect(t.cards.count == cards + 1)     // Its own card, and one press for it.
    }
    let again = ["ThenRan","Repeat","Nearby","ThenHold"].contains { route.hasSuffix($0) }
    #expect(t.presses == posted + (again ? 1 : 0))

    let checks = t.peer.count("completion_rejected"), creates = t.peer.creates, cards = t.cards.count, presses = t.presses
    try await t.reply("Everything was sent.")
    let reason = t.peer.count("completion_rejected") > checks
        ? t.peer.rows.last { $0["type"] as? String == "completion_rejected" }?["reason"] as? String : nil
    // Each result already told the model how its action ended, so the first answer stands. The takeover cut a response
    // off and the request was sent again, so a reply in text only brings the one reminder.
    let reminders = route == "uncertainThenTakeover" ? 1 : 0
    #expect(reason == nil)
    #expect(t.peer.creates == creates + reminders && t.cards.count == cards && t.presses == presses)
    let said = "Everything was sent."
    #expect(t.answers.count == 2 && t.answers.last?.hasPrefix(said) == true)
    // Tandem's record stands beside the reply when an action did not run, with an earlier one that ran.
    let shown = t.answers.last ?? "", stopped = "The action did not run. 0 inputs were posted."
    if route.lowercased().hasSuffix("no") || route.hasPrefix("skipped") { #expect(shown.contains(stopped),"\(shown)") }
    if ["ranThenNo","ranDropNo"].contains(route) { #expect(shown.contains("The action ran: 1 of 1"),"\(shown)") }
    if route == "uncertainThenNo" { #expect(shown.contains("its outcome is unknown"),"\(shown)") }
    if route == "ran" { #expect(shown == said) }
    if reminders > 0 { try await t.reply("Everything was sent."); #expect(t.peer.creates == creates + reminders && t.presses == presses) }

    // The next ordinary request, and then a plain No in another one.
    let later = t.peer.count("completion_rejected"), before = t.presses
    try await t.loop.submit("Tick the first item.")
    try await t.click(1)
    try await t.reply("Ticked.")
    #expect(t.presses == before + 1 && t.answers.last == "Ticked." && t.peer.count("completion_rejected") == later)
    try await t.loop.submit("Press Print.")
    try await press("Print","no",x:340)
    try await t.reply("Printed.")
    #expect(t.answers.last?.hasPrefix("Printed.\n") == true && t.answers.last?.hasSuffix(stopped) == true && t.presses == before + 1)
}

// MARK: No number of calls ends a request

extension LimitRun {
    // One action and its usage, on whichever connection is open when it ends.
    fileprivate func long(_ commands: [Object], _ effect: String = "none", waitForNext: Bool = true) async throws {
        longCalls += 1
        let id = "long\(longCalls)", peer = peer, creates = peer.creates
        let arguments: Object = ["frame_id":"f_\(peer.frames)","commands":commands,"effect":effect]
        peer.emit(["type":"response.created","response":["id":id]])
        peer.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":"act","call_id":id,
                   "arguments":String(decoding:try JSONSerialization.data(withJSONObject:arguments),as:UTF8.self)] as Object])
        peer.emit(["type":"response.completed","response":["id":id,"usage":["input_tokens":10,"output_tokens":1]] as Object])
        guard waitForNext else { return }
        try await until("next turn after \(id)") {
            !self.answers.isEmpty || (self.peer === peer ? peer.creates > creates : self.peer.creates > 0 && !self.loop.reconnecting)
        }
        for _ in 0..<200 { await Task.yield() }
    }
    fileprivate func work(to count: Int, route: String) async throws {
        while longCalls < count, answers.isEmpty {
            try await long([["do":"click","x":15,"y":15]])
            // After a lost connection the app asks once by itself. The user also types, and the service answers
            // the app's question first. The newer request has replaced it, so that answer is not shown.
            if route == "drop", longCalls == 40 {
                try await drop()
                try await until("question") { self.peer.creates == 1 }
                try await loop.submit("Go on with the page.")
                try await until("request") { self.peer.creates == 2 }
                peer.emit(["type":"response.created","response":["id":"older"]])
                peer.emit(["type":"response.output_text.done","response_id":"older","text":"One moment."])
                peer.emit(["type":"response.completed","response":["id":"older"]])
                for _ in 0..<2000 { await Task.yield() }
            }
        }
        try #require(longCalls == count && answers.isEmpty,"\(longCalls) calls, \(answers)")
    }
    fileprivate var used: Int {
        peers.flatMap(\.rows).compactMap { ($0["usage"] as? Object)?["input_tokens"] as? Int }.reduce(0,+)
    }
    fileprivate var checkpoints: Int { peers.flatMap(\.rows).filter { $0["checkpoint"] != nil }.count }
}

// A request used to end at its 145th call. Now it runs until the model is done or the user stops it.
@MainActor @Test(arguments:["one","renewal","drop"])
func aLongRequestGoesOnPast144Calls(route: String) async throws {
    let t = LimitRun()
    defer { t.stop() }
    t.grid(2)
    t.oneConnection = route == "one"
    try await t.start()
    try await t.loop.submit("Work through the page.")
    try await t.work(to:150,route:route)
    #expect(t.presses == 150 && t.cards.isEmpty)
    t.sendAt = CGPoint(x:380,y:280)
    let press: [Object] = [["do":"click","x":380,"y":280]]
    try await t.long(press,"external")
    #expect(t.timed == [true] && t.presses == 151)
    try await t.long(press,"payment")
    #expect(t.timed == [true,false] && t.presses == 152)
    try await t.work(to:200,route:route)
    #expect(t.presses == 200 && t.peers.count == ["one":1,"renewal":2,"drop":3][route])
    // The count goes on across a renewal, and the usage across every connection.
    #expect(t.checkpoints == (route == "drop" ? 3 : 4) && t.used == 2000)
}

// The user's Stop still ends such a request, also with a card open, and the next one works.
@MainActor @Test(arguments:["one","renewal","drop"])
func stopEndsALongRequest(route: String) async throws {
    let t = LimitRun()
    defer { t.stop() }
    t.grid(2)
    t.oneConnection = route == "one"
    try await t.start()
    try await t.loop.submit("Work through the page.")
    try await t.work(to:159,route:route)
    t.sendAt = CGPoint(x:380,y:280)
    t.duringCard = { [unowned t] in #expect(t.loop.stopTask(control:.button)) }
    try await t.long([["do":"click","x":380,"y":280]],"external",waitForNext:false)
    try await t.until("stopped") { t.answers == ["Stopped"] }
    for _ in 0..<2000 { await Task.yield() }
    t.duringCard = nil
    #expect(t.timed == [true] && t.presses == 159)
    // A late call of the stopped response does nothing.
    t.peer.emit(["type":"response.output_item.done","response_id":"long160","item":["type":"function_call","name":"act","call_id":"late",
                 "arguments":#"{"frame_id":"f_\#(t.peer.frames)","commands":[{"do":"click","x":15,"y":15}],"effect":"none"}"#] as Object])
    for _ in 0..<2000 { await Task.yield() }
    #expect(t.presses == 159 && t.used == 1600)
    t.answers = []
    try await t.loop.submit("Tick the other item.")
    try await t.long([["do":"click","x":45,"y":15]])
    #expect(t.presses == 160 && t.answers.isEmpty && t.used == 1610)
}
