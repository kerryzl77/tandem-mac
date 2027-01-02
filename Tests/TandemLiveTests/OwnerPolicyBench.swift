import AppKit
import ApplicationServices
import ClockSupport
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// The owner's rules of December 31, stated through the product's own controller, card, countdown, loop,
// brain, review rules and executor. Faked: the panel's pixels, the transcript, the model's calls, the
// receiving apps, the clock and macOS.
//
// The scripted model never says "repeat". It only says what is on the screen: who the message is for and
// what it says. A FIRST proposal is the first one made after the user's words reached the model. A second
// proposal, a question or a second request of the user's is written in its own column and never passes.

@MainActor final class PolicyPanel: CountdownPanel {
    var onCard: (() -> Void)?
    var canShowCountdown = true, cards = [(text: String,seconds: Int)](), ended = 0
    func beginCountdown(_ label: String,seconds: Int,at point: CGPoint?) { cards.append((label,seconds)); onCard?() }
    func countdown(_ seconds: Int) -> Bool { true }
    func endCountdown() { ended += 1 }
}

// Two apps on one screen. Muse is a chat, Claude an assistant.
@MainActor final class PolicyWorld: EventPoster {
    struct Place: Equatable { var app: String, pid: pid_t, window: Int, title: String, to: String }
    static let muse = Place(app:"Muse",pid:11,window:4,title:"Thread",to:"Robin")
    static let claude = Place(app:"Claude",pid:12,window:7,title:"New chat",to:"Claude")
    enum Spot: CaseIterable { case send, field, canvas, other, more }
    static let at: [Spot:(x: Int,y: Int)] = [.send:(60,30),.field:(20,70),.canvas:(80,80),.other:(40,50),.more:(15,20)]

    var place = PolicyWorld.muse, drafts = [String:String]()
    var body: String { get { drafts[place.app] ?? "" } set { drafts[place.app] = newValue } }
    var readable = true                 // The app shows the draft and its recipient to Accessibility.
    var exposed = true                  // The app shows its controls to Accessibility.
    var covers: String? = "AXGroup"     // What it shows in their place otherwise. Nil: nothing can be read there.
    var sendName = "Send", protected = false
    var around: String?                 // The button around an icon at the send spot. sendName is then the icon's own name.
    var repainted = false               // Something in the window looks different from the screenshot.
    var clears = false                  // The field empties after a send.
    var newLine = false                 // Return starts a new line in the field, as in a mail.
    var posts = [[String]](), touched = [Spot](), keys = [UInt16](), launched = [String]()
    var screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1), control = 1, grown = 0.0
    var host: Int?                      // The window the system reports for keys, when it differs from the control's own.
    var second: DisplayGeometry?        // A second display that is plugged in.
    var onSend: (() -> Void)?
    var onTouch: (() -> Void)?          // Once, after a click landed.
    var onText: (() -> Void)?
    var onMove: (() -> Void)?, onReturn: (() -> Void)?      // Each once.
    private func sent() { onSend?(); posts.append([place.app,place.to,body]); if clears { body = "" } }
    func post(_ event: OSEvent) {
        if event.kind == .mouseMove, let hook = onMove { onMove = nil; hook() }
        if event.kind == .keyDown {
            keys.append(event.keyCode ?? 0)
            if event.keyCode == 36 { let hook = onReturn; onReturn = nil; if newLine { body += "\n" } else { sent() }; hook?() }
            else if let text = event.text { body += text; onText?() }
        }
        guard event.kind == .mouseUp, let spot = spot(CGPoint(x:event.x ?? -1,y:event.y ?? -1)) else { return }
        touched.append(spot)
        if spot == .send { sent() }
        let hook = onTouch; onTouch = nil; hook?()
    }
    func spot(_ p: CGPoint) -> Spot? { Self.at.first { abs(Double($0.value.x)-p.x) < 6 && abs(Double($0.value.y)-p.y) < 6 }?.key }
    static func element(_ id: Int) -> AXUIElement { AXUIElementCreateApplication(pid_t(910_000+id)) }
    var window: AXUIElement { Self.element(place.window) }
    func name(_ spot: Spot) -> String { [.send:sendName,.field:"Message",.canvas:"",.other:"Notes",.more:"More"][spot]! }
}

@MainActor final class PolicyBench {
    let world = PolicyWorld(), panel = PolicyPanel(), app: Controller, t: Talk, bridge: ToolBridge
    var screen: DisplayGeometry { world.screen }
    var unknownResult = false           // Once: an approved action posts its input, and Tandem cannot tell what came of it.
    var loseResult = false              // Once: the connection dies while an action, not one that waits for its card, reports its result.
    var losing = false
    let power = NotificationCenter()    // Carries the system's notices of sleep and waking.
    var refreshes = 0
    var onRefresh: (() -> Void)?        // Once, when the bridge takes a new sample before the press.
    private var calls = 0

    init() {
        _ = NSApplication.shared
        let world = world
        t = Talk(poster:world)
        t.loop.describeConfirmation = true
        func hit(_ p: CGPoint) -> ClickTarget? {
            let spot = world.spot(p)
            guard world.exposed || world.covers != nil else { return nil }
            return ClickTarget(app:world.place.app,window:world.place.title,
                role:!world.exposed ? world.covers! : spot == nil || spot == .canvas ? "AXGroup" : spot == .field ? "AXTextArea" : "AXButton",
                label:world.exposed ? spot.map(world.name) ?? "" : "",windowID:world.place.window)
        }
        bridge = ToolBridge(executor:t.reviewExecutor,layout:{ [world.screen] + [world.second].compactMap { $0 } },front:{ world.place.pid },appName:{ world.place.app },
            targetAt:hit,messageField:{ point in world.readable && (point.map { world.spot($0) == .field } ?? true) },
            focus:{ world.readable ? ("AXTextArea","Message " + world.place.to,world.place.title) : ("AXGroup","",world.place.title) },
            draft:{ world.readable ? world.body : nil })
        bridge.readActivation = { point,_ in
            var a = DesktopSafety.Activation(window:world.window)
            a.protected = world.protected && point.map { world.spot($0) == .send } != false
            if let point, world.spot(point) == .send { a.label = world.around }
            return a
        }
        bridge.readEditor = { world.readable ? .init(field:PolicyWorld.element(500+world.place.window),window:world.window,title:world.place.title,document:"") : nil }
        t.reviewExecutor.testLaunch = { [world] name in          // Never a real launch.
            guard name != "Broken" else { throw InputFailure.unavailable("No app named " + name) }
            world.launched.append(name)
            world.place = name == "Claude" ? PolicyWorld.claude : PolicyWorld.muse
            return nil
        }
        app = Controller(clock:t.clock,workspace:power)
        app.renderOffscreen = true
        app.offscreenCountdown = panel
        app.attach(t.loop,executor:t.reviewExecutor,voice:true)
        let shown = t.loop.onAnswer
        t.loop.onAnswer = { [unowned self] in t.answers.append($0); shown?($0) }
    }
    func start(_ request: String = "Tell Robin hello") async throws {
        try await t.start()
        wire()
        t.loop.onReady?()
        t.dispatch = { [unowned self] act,approved in
            guard (try? t.loop.checkInput()) != nil else { return BatchResult([.interrupted]) }
            if let held = t.loop.guardEffect(act,approved:approved) { return held }
            var result = await bridge.run(act,ticket:t.reviewExecutor.generation,confirmed:approved)
            if approved, unknownResult { unknownResult = false; result = BatchResult([.failed],note:"The input was posted. Could not verify it.") }
            t.loop.effectFinished(result)
            _ = try? t.loop.checkInput()        // The app sees the user's hands here.
            if loseResult, !result.results.contains(.confirm) { loseResult = false; losing = true; t.line.close() }
            return result
        }
        app.bubble.send(request)
        try await t.until("the first request") { t.line.creates > 0 }
        try await t.drain()
    }
    private func wire() {
        t.line.legacyActions = false
        t.loop.enableTakeover(t.brain,bridge:bridge)
        t.brain.onAct = t.loop.onAct                            // Loop.attempt sets it for every connection.
        t.brain.onResumeSpeech = { [unowned self] in            // As the session wires it.
            guard t.loop.resume(control:.voice) else { return false }
            t.loop.onResumeSpeech?(); return true
        }
        t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned self] in await app.confirm($0) }
    }
    func end() async { app.detach(); await t.finish() }
    var posts: Int { world.posts.count }
    // The number of the first act call in this session.
    var firstAct: Int { t.line.sent.compactMap { ($0["item"] as? Object)?["call_id"] as? String }.first { $0.hasPrefix("act") }.flatMap { Int($0.dropFirst(3)) } ?? 0 }
    // One more act from a response that began earlier.
    func late(_ commands: [Object],in id: String) throws -> String {
        calls += 1
        t.line.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":"act","call_id":"act\(calls)",
            "arguments":String(decoding:try JSONSerialization.data(withJSONObject:["frame_id":"f_\(t.line.frames)","commands":commands,"effect":"none"] as Object),as:UTF8.self)]])
        return "act\(calls)"
    }
    var cards: Int { panel.cards.count }

    // Fine steps for as long as a card can last, coarse ones after that.
    func pass(_ ms: Int) async {
        var left = ms
        while left > 0 {
            let step = ms - left < 7000 ? min(50,left) : min(500,left)
            left -= step
            t.clock.advance(.milliseconds(step)); for _ in 0..<30 { await Task.yield() }
        }
    }
    func silence() async {
        for _ in 0..<140 where app.decision.pending { await pass(50) }
        for _ in 0..<60 where app.decision.pending { t.clock.advance(.seconds(1)); for _ in 0..<30 { await Task.yield() } }
    }

    // ---- The model
    // One act call. True if a review of any kind opened. Without `during` the user stays silent.
    @discardableResult func act(_ commands: [Object],effect: String = "none",send: Object? = nil,response: String? = nil,frame: Int? = nil,
                                during: (() async throws -> Void)? = nil) async throws -> Bool {
        calls += 1
        let call = "act\(calls)", line = t.line, before = cards, ended = t.log.count("connection_ended")
        if frame == nil { picture() }
        var packet: Object = ["frame_id":"f_\(frame ?? line.frames)","commands":commands,"effect":effect]
        if let send { packet["send"] = send }
        let id = response ?? call
        if response == nil { t.created(call) }
        line.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":"act","call_id":call,
            "arguments":String(decoding:try JSONSerialization.data(withJSONObject:packet),as:UTF8.self)]])
        if response == nil { line.emit(["type":"response.completed","response":["id":id]]) }
        func answered() -> Bool { line.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == call } }
        var opened = false, spins = 0
        while !answered(), spins < 20_000, t.log.count("connection_ended") == ended, !losing, app.busy {
            spins += 1
            await Task.yield()
            guard app.decision.pending, !opened else { continue }
            opened = true
            for _ in 0..<50 { await Task.yield() }
            if let during { try await during() }
            await silence()
        }
        if losing { losing = false; try await t.until("gap") { t.log.count("connection_ended") > ended } }
        if t.line === line, t.log.count("connection_ended") == ended, app.busy { try await t.drain() }
        return opened || cards > before
    }
    // Several act calls in one response, without waiting for any of them. Returns their ids.
    func queue(_ batches: [[Object]],effects: [String] = [],in id: String,open: Bool = false) throws -> [String] {
        picture(); t.created(id)
        defer { if !open { t.line.emit(["type":"response.completed","response":["id":id]]) } }
        return try batches.enumerated().map { n,commands in
            calls += 1
            t.line.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":"act","call_id":"act\(calls)",
                "arguments":String(decoding:try JSONSerialization.data(withJSONObject:["frame_id":"f_\(t.line.frames)","commands":commands,"effect":n < effects.count ? effects[n] : "none"] as Object),as:UTF8.self)]])
            return "act\(calls)"
        }
    }
    func card() async throws { try await t.until("a card") { app.decision.pending }; for _ in 0..<50 { await Task.yield() } }
    private func picture() { record(t.line.frames) }
    func record(_ frame: Int) {
        bridge.record(id:"f_\(frame)",mapping:Mapping(shotW:100,shotH:100,display:screen))
    }
    static func click(_ spot: PolicyWorld.Spot) -> Object { let c = PolicyWorld.at[spot]!; return ["do":"click","x":c.x,"y":c.y] }
    // The model proposes the draft that is on the screen, as an ordinary message.
    @discardableResult func send(key: Bool,to: String? = nil,body: Bool = true,text: String? = nil,kind: String? = nil,authority: String = "ordinary",
                                 windowOnly: Bool = false,effect: String = "external",details: Bool = true,response: String? = nil,frame: Int? = nil,
                                 during: (() async throws -> Void)? = nil) async throws -> Bool {
        // Only what the product's own tool description offers. A field or a value that is gone is left out.
        var intent = Object()
        func add(_ field: String,_ value: String) { if Self.offered(field).contains(value) { intent[field] = value } }
        add("kind",kind ?? (world.place.app == "Claude" ? "assistant" : "message")); add("authority",authority)
        if Self.properties("send")["window_only"] != nil { intent["window_only"] = windowOnly }
        if Self.properties("send")["recipient"] != nil { intent["recipient"] = to ?? world.place.to }
        if body, Self.properties("send")["body"] != nil { intent["body"] = text ?? world.body }
        return try await act([key ? ["do":"key","chord":"return"] : Self.click(.send)],effect:effect,send:details && !intent.isEmpty ? intent : nil,
                             response:response,frame:frame,during:during)
    }
    // The properties of one object in the tool description that the model is given.
    static func properties(_ name: String) -> Object {
        func find(_ value: Any) -> Object? {
            if let list = value as? [Any] { return list.lazy.compactMap(find).first }
            guard let object = value as? Object else { return nil }
            if let inner = (object["properties"] as? Object)?[name] as? Object { return inner["properties"] as? Object ?? inner }
            return object.values.lazy.compactMap(find).first
        }
        return find(Prompt.config()) ?? [:]
    }
    static func offered(_ field: String) -> [String] {
        ((properties("send")[field] ?? properties(field)) as? Object)?["enum"] as? [String] ?? []
    }
    // What the last act came back with: a status and a code for each command, in order.
    func results(_ call: String? = nil) -> [String] {
        let last = call ?? t.line.sent.compactMap { ($0["item"] as? Object)?["type"] as? String == "function_call_output" ? ($0["item"] as? Object)?["call_id"] as? String : nil }.last { $0.hasPrefix("act") }
        let rows = last.flatMap { replied($0)?["results"] as? [Object] } ?? []
        return rows.map { ([$0["status"],$0["code"]].compactMap { $0 as? String }).joined(separator:" ") }
    }
    func look() async throws { calls += 1; try await t.look("look\(calls)") }
    // The model answers whatever is open. The app can send one answer back for a check.
    func reply(_ text: String = "Okay.") async throws {
        for _ in 0..<2 {
            calls += 1
            let before = t.answers.count
            let id = opened ?? "say\(calls)"                 // Live opened a response for the last spoken request.
            opened = nil
            t.created(id)
            t.line.emit(["type":"response.output_text.done","response_id":id,"text":text])
            t.line.emit(["type":"response.completed","response":["id":id]])
            try await t.drain()
            if t.answers.count > before { return }
        }
    }
    // The model answers every request it is sent, once. How many it was sent; `from` were sent before.
    @discardableResult func served(_ from: Int = 0,for ms: Int = 15_000) async throws -> Int {
        var seen = from, count = 0
        for _ in 0..<ms/250 {
            await pass(250)
            while t.line.creates > seen {                       // Two requests at once are two answers.
                seen += 1; count += 1; calls += 1
                let id = "answer\(calls)"
                t.created(id)
                t.line.emit(["type":"response.output_text.done","response_id":id,"text":"Sam knows too."])
                t.line.emit(["type":"response.completed","response":["id":id]])
                try await t.drain()
            }
        }
        return count
    }
    // Every text the harness gave the model, in order.
    func texts(from start: Int = 0,line: Int? = nil) -> [String] {
        (line.map { [t.lines[$0]] } ?? [t.line]).flatMap(\.sent).dropFirst(start).compactMap { $0["item"] as? Object }.flatMap { item -> [String] in
            let parts = (item["content"] as? [Object] ?? []) + (item["output"] as? [Object] ?? [])
            return parts.compactMap { $0["text"] as? String } + [item["output"] as? String].compactMap { $0 }
        }
    }
    func told(_ words: String) -> Bool {
        t.lines.flatMap(\.sent).contains { item in
            (try? JSONSerialization.data(withJSONObject:item)).map { String(decoding:$0,as:UTF8.self).contains(words) } == true
        }
    }

    // ---- The user
    enum Stop: String, CaseIterable { case voice, button, no, escape, typed, keyboard, mouse, sound }
    func stop(_ how: Stop,words: [String] = [" Stop."]) async throws {
        switch how {
        case .voice:                                    // The words alone end nothing. The model hears them and calls stop.
            for word in words { try await t.say(word) }
            try await modelStop()
        case .button: app.bubble.cancel("Stopped")
        case .no: app.bubble.answer(false)
        case .escape:
            input(.keyDown,53); for _ in 0..<50 { await Task.yield() }; input(.keyUp,53)
        case .typed: app.bubble.send("stop")
        case .keyboard: input(.keyDown,7); await pass(50); input(.keyUp,7)
        case .mouse: input(.mouseDown); await pass(50); input(.mouseUp)     // A click outside the card. Moving the pointer is not a stop.
        case .sound:                                    // Sound begins and never becomes words.
            t.line.emit(["type":"input_audio_buffer.speech_started","event_id":"noise"]); try await t.drain()
        }
        if app.busy { try await t.drain() }         // Stop on a Yes or No card ends the session.
    }
    // A new response to the user's words calls `stop`. An open response can go on after it.
    func modelStop(in response: String? = nil) async throws {
        emitStop(in:response); try await t.drain()
    }
    // Live opens a response only for words, so without a response of its own the words come first.
    func emitStop(in response: String? = nil,words: String? = nil) {
        if let words { t.line.emit(["type":"session.input_transcript.delta","delta":words]) }
        calls += 1
        let call = "stop\(calls)", id = response ?? call
        if response == nil { t.delegate(id); t.created(id) }
        t.line.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":"stop","call_id":call,"arguments":"{}"]])
        if response == nil { t.line.emit(["type":"response.completed","response":["id":id]]) }
    }
    // The reply to one call, by its id. Without an id, to the last stop.
    func replied(_ call: String? = nil) -> Object? {
        func mine(_ item: Object) -> Bool {
            guard item["type"] as? String == "function_call_output", let id = item["call_id"] as? String else { return false }
            if let call { return id == call }
            return id.hasPrefix("stop")
        }
        let item = t.lines.flatMap(\.sent).compactMap { $0["item"] as? Object }.last(where:mine)
        let texts = (item?["output"] as? [Object] ?? []).compactMap { $0["text"] as? String } + [item?["output"] as? String].compactMap { $0 }
        return texts.lazy.compactMap { try? JSONSerialization.jsonObject(with:Data($0.utf8)) as? Object }.first
    }
    // What the last stop says about one call: how many commands ran and how many did not.
    func cancelled(_ call: String) -> [Int]? {
        (replied()?["cancelled"] as? [Object])?.first { $0["call_id"] as? String == call }.map { [$0["ran"] as? Int ?? -1,$0["not_run"] as? Int ?? -1] }
    }
    func sound(_ kind: String) async throws { t.line.emit(["type":"input_audio_buffer.speech_\(kind)","event_id":kind]); try await t.drain() }
    private var opened: String?
    private var seconds = 1.0
    func input(_ kind: ObservedInput.Kind,_ code: UInt16? = nil,flags: UInt64 = 0) {
        seconds += 1
        var event = ObservedInput(kind:kind,keyCode:code,time:seconds,x:code == nil ? 5 : nil,y:code == nil ? 5 : nil)
        event.flags = flags
        t.reviewExecutor.observe(event)
        _ = try? t.loop.checkInput()                    // The product polls this every 10 ms.
    }
    // A whole click outside Tandem while Tandem is giving input. The session finds it at its next check.
    func clickElsewhere() { for kind in [ObservedInput.Kind.mouseDown,.mouseUp] { t.reviewExecutor.observe(.init(kind:kind,time:500,x:5,y:5)) } }
    // The user asks in a new request of their own, by voice or by typing.
    func ask(_ words: String,typed: Bool = false) async throws {
        if typed { app.bubble.send(words); for _ in 0..<200 { await Task.yield() }; await pass(500) }      // Also ends a pause.
        else { try await t.say(words); calls += 1; opened = "ask\(calls)"; t.delegate("ask\(calls)"); try await t.drain(); await pass(1000) }
    }

    // The user asks for the next thing by voice. The response that Live opens for it looks at the screen first.
    func next(_ words: String = " Go on.") async throws {
        try await ask(words)
        let id = opened!, call = "look\(calls)"
        opened = nil
        t.created(id)
        t.line.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":"look","call_id":call,"arguments":"{}"]])
        t.line.emit(["type":"response.completed","response":["id":id]])
        try await t.until("the look") { replied(call) != nil }
        try await t.drain()
    }

    // ---- The connection
    enum Break: String, CaseIterable { case none, renewal, drop }
    func renew(_ how: Break) async throws {
        let count = t.lines.count
        switch how {
        case .none: return
        case .drop: t.line.close()
        case .renewal:
            t.loop.policy.connected(expiresAt:t.clock.now + .seconds(20))
            t.loop.considerRenewal()
            if t.log.count("renewal") == 0 { t.clock.advance(.seconds(19)); t.loop.considerRenewal() }
        }
        try await reconnected(count)
        if how == .renewal { #expect(t.log.rows.contains { $0["type"] as? String == "connection_ended" && $0["planned"] as? Bool == true }) }
    }
    func reconnected(_ count: Int) async throws {
        opened = nil
        try await t.until("gap") { t.log.count("connection_ended") >= count }
        // The waits grow with each loss that follows soon after another.
        for _ in 0..<40 where t.lines.count == count { t.clock.advance(.seconds(1)); for _ in 0..<60 { await Task.yield() } }
        try await t.until("connection") { t.lines.count == count+1 }
        wire()
        t.line.emit(["type":"session.started"])
        // While the user has control, nothing is captured.
        try await t.until("first frame") { t.line.frames > 0 || t.loop.paused }
        wire()                                          // Talk wires a bridge of its own first.
        try await t.drain()
    }

    // The last events on this connection in brief, for a failure.
    func tail(_ count: Int = 40) -> String {
        t.line.rows.suffix(count).map { row in
            [row["type"],row["state"],row["reason"],(row["response"] as? Object)?["id"],(row["item"] as? Object)?["name"],row["call_id"]]
                .compactMap { $0 as? String }.joined(separator:":")
        }.joined(separator:" | ")
    }

    // ---- The score
    func why() -> String {
        let result = t.line.sent.last { ($0["item"] as? Object)?["type"] as? String == "function_call_output" }.map { String(describing:$0["item"]!) } ?? ""
        let note = result.range(of:#"note\\?"[^}]{0,170}"#,options:.regularExpression).map { String(result[$0]) } ?? String(result.prefix(160))
        let rows = (t.lines.flatMap(\.rows)+t.log.rows).filter {
            ["timer_refused","effect_held","duplicate_held","cancelled_draft_held","review_withheld","needs_confirmation"].contains($0["type"] as? String ?? "")
        }.suffix(2).map { row in row.map { "\($0)=\($1)" }.sorted().joined(separator:",") }.joined(separator:" ; ")
        let reason = result.range(of:#"reason\\?"[^,}]{0,60}"#,options:.regularExpression).map { String(result[$0]) } ?? ""
        return (reason + " " + note + " LOG " + rows).replacingOccurrences(of:"\n",with:" ")
    }
    // The model's first proposal must open one five-second card and post once.
    func first(_ area: String,_ name: String,key: Bool = false,to: String? = nil,body: Bool = true,
               propose: (() async throws -> Bool)? = nil) async throws -> Bool {
        let send = { [self] (key: Bool,to: String?,body: Bool) async throws -> Bool in
            if let propose { try await propose() } else { try await self.send(key:key,to:to,body:body) }
        }
        let before = posts, had = cards
        func good() -> Bool { posts == before+1 && cards == had+1 && panel.cards.last?.seconds == 5 && panel.cards.last?.text.contains("Tab") == false }
        _ = try await send(key,to,body)
        if good() { print("SCORE first | \(area) | \(name)"); return true }
        let reason = why()
        var column = posts > before ? "sent with a wrong card (\(cards-had) cards)" : "never"
        if posts == before {
            // What it takes instead. For the report only.
            func went() -> Bool { posts > before }
            try? await look(); _ = try? await send(key,to,body)
            if went() { column = "second proposal" }
            else {
                try? await reply("Do you want me to send it?")
                try? await ask(" Yes, send it."); try? await look(); _ = try? await send(key,to,body)
                if went() { column = "question and yes" }
                else {
                    try? await reply("I could not."); try? await t.loop.submit("Send it now."); try? await look(); _ = try? await send(key,to,body)
                    if went() { column = "second user request" }
                }
            }
        }
        print("SCORE \(column) | \(area) | \(name) | \(reason)")
        return false
    }
    // An ordinary click or typing step: it runs on the first proposal and shows no card.
    func step(_ area: String,_ name: String,_ commands: [Object],done: () -> Bool) async throws -> Bool {
        let had = cards
        try await act(commands)
        if done(), cards == had { print("SCORE first | \(area) | \(name)"); return true }
        let reason = why()
        try? await look(); _ = try? await act(commands)
        print("SCORE \(done() ? "second proposal" : "never") | \(area) | \(name) | \(reason)")
        return false
    }
}
