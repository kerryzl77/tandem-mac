import CryptoKit
import ClockSupport
import CoreMedia
import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import TandemLive
@testable import TandemCore
import TandemInput
@testable import TandemCapture
@testable import TandemSession
import TandemMemory

@MainActor private final class Playback: Brain, SessionLog {
    let (events, stream) = AsyncStream<Data>.makeStream()
    var sent: [Object] = []
    var rows: [Object] = []
    var captures = 0
    func connect(key: String) async throws {}
    var failNextSend = false
    func send(_ event: Object) throws {
        if failNextSend { failNextSend = false; throw Failure("Injected wake send failure") }
        sent.append(event)
    }
    func close() { stream.finish() }
    func write(_ direction: String, _ event: Object) { rows.append(event) }
    func safe(_ text: String) -> String { text }
    func shot() -> LiveBrain.Snapshot {
        captures += 1
        return (Frame(id: "f_\(captures)", bounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
                      width: 1512, height: 982), Data([0, 1]), captures)
    }
}

@MainActor @Test func replayScroll6978C2AC() async throws {
    // Received events from the M2 scroll log. Drop billing and shorten IDs.
    let raw = #"""
    {"type":"session.started"}
    {"text":"I’ll scroll the fixture list until row 60 is visible.","type":"response.output_text.done"}
    {"type":"response.output_item.done","item":{"call_id":"a","type":"function_call","name":"act","arguments":"{\"frame_id\":\"f_1\",\"commands\":[{\"do\":\"scroll\",\"x\":406,\"y\":655,\"dy\":1041}]}"}}
    {"type":"response.completed"}
    {"type":"response.output_item.done","item":{"arguments":"{\"frame_id\":\"f_2\",\"commands\":[{\"do\":\"scroll\",\"x\":406,\"y\":655,\"dy\":900}]}","name":"act","call_id":"b","type":"function_call"}}
    {"type":"response.completed"}
    {"text":"DONE — “Row 60” is visible.","type":"response.output_text.done"}
    {"type":"response.completed"}
    """#
    let fake = Playback()
    for line in raw.split(separator: "\n") { fake.stream.yield(Data(line.utf8)) }
    fake.close()
    var commands: [Command?] = []
    let brain = LiveBrain(transport: fake, log: fake, capture: fake.shot, execute: { act, approved in
        #expect(!approved)
        #expect(act.frame_id == "f_\(fake.captures)")
        commands.append(contentsOf: act.commands)
        return BatchResult([.ok])
    }, confirm: { _ in false })
    let final = try await brain.run {}
    #expect(final == "DONE — “Row 60” is visible.")
    #expect(commands == [.scroll(x: 406, y: 655, dx: 0, dy: 1041), .scroll(x: 406, y: 655, dx: 0, dy: 900)])
    #expect(fake.captures == 3)
    let outputs = fake.sent.compactMap { $0["item"] as? Object }.filter { $0["call_id"] != nil }
    #expect(outputs.compactMap { $0["call_id"] as? String } == ["a", "b"])
    for (i, output) in outputs.enumerated() {
        let content = try #require(output["output"] as? [Object])
        let label = try #require(content.first?["text"] as? String)
        let json = try #require(JSONSerialization.jsonObject(with: Data(label.utf8)) as? Object)
        #expect(json["frame_id"] as? String == "f_\(i + 2)")
        #expect(json["results"] as? [[String: String]] == [["status": "succeeded"]])
        #expect(content.last?["type"] as? String == "input_image")
    }
}

@Test func unchangedActions() {
    var tracker = Repetitions()
    func record(_ commands: [Command?]?, screen: Int) -> Bool { tracker.record(commands, screen: screen) }
    let action: [Command?] = [.key(["cmd", "n"])]
    #expect(!record(nil, screen: 1))
    for _ in 1...2 { #expect(!record(action, screen: 1)) }
    #expect(record(action, screen: 1))
    #expect(!record(action, screen: 2))
    #expect(!record(action, screen: 2))
    #expect(!record([.type("hello")], screen: 2))
    #expect(!record(action, screen: 2))
}

@MainActor @Test(arguments: [true, false]) func confirmation(allow: Bool) async throws {
    let fake = Playback()
    let call = #"{"type":"response.output_item.done","item":{"type":"function_call","name":"act","call_id":"a","arguments":"{\"frame_id\":\"f_1\",\"commands\":[{\"do\":\"click\",\"x\":50,\"y\":34}]}"}}"#
    for line in [#"{"type":"session.started"}"#, call, call, #"{"type":"response.completed"}"#,
                 #"{"type":"response.output_text.done","text":"DONE “OK”"}"#, #"{"type":"response.completed"}"#] {
        fake.stream.yield(Data(line.utf8))
    }
    fake.close()
    var posted = 0, decisions = 0
    let brain = LiveBrain(transport: fake, log: fake, capture: fake.shot, execute: { _, approved in
        if !approved { return BatchResult([.confirm]) }
        posted += 1
        return BatchResult([.ok])
    }, confirm: { pending in
        #expect(pending.contains("click"))
        decisions += 1
        return allow
    })
    brain.endOnRefusal = true   // As a harness run does. The app keeps the session.
    let answer = try await brain.run {}
    #expect(answer == (allow ? "DONE “OK”" : "REFUSED"))
    #expect(decisions == 1)
    #expect(posted == (allow ? 1 : 0))
    if !allow {
        #expect(fake.captures == 1)
        #expect(!fake.sent.contains { $0["type"] as? String == "response.create" })
        #expect(throws:CancellationError.self) { try brain.text("late input") }
    }
    #expect(brain.acts == 1)
}

@MainActor @Test func sessionStorage() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let token = UUID().uuidString
    let log = try EventLog(url: url, secret: token)
    let bytes = Data("private media".utf8).base64EncodedString()
    log.write("local", ["type": "request", "text": "hello " + token])
    log.write("receive", ["type": "response.event", "event": ["type": "response.audio.delta", "delta": bytes]])
    log.write("send", ["type": "result", "results": [["status": "succeeded"]],
                       "output": [["type": "input_image", "image_url": "data:image/jpeg;base64," + bytes]],
                       "screenshot": bytes, "audio": ["data": bytes]])
    let text = try String(contentsOf: url, encoding: .utf8)
    #expect(!text.contains(token))
    #expect(!text.contains(bytes))
    #expect(text.contains("succeeded"))
    #expect(text.contains("hello"))
    let lines = text.split(separator: "\n")
    #expect(lines.count == 3)
    for line in lines {
        let json = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object)
        #expect(json["uptime"] is Double)
    }
}

@Test func crosshairUsesTopLeftPixels() throws {
    let ctx = try #require(CGContext(data: nil, width: 80, height: 100, bitsPerComponent: 8, bytesPerRow: 320,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let blank = try #require(ctx.makeImage())
    let image = try Capture.draw(blank, crosshair: CGPoint(x: 31, y: 20))
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: 80, height: 100))
    let pixels = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
    func red(_ x: Int, _ y: Int) -> Bool { pixels[320*y + x*4] > 220 && pixels[320*y + x*4 + 1] == 0 }
    #expect(red(31, 20))
    #expect(red(31, 9))
    #expect(red(42, 20))
    #expect(!red(31, 80))
    #expect(!red(42, 9))
}

@Test func liveConfigUsesDesktopPolicy() throws {
    let config = Prompt.config()
    let delegation = try #require(config["delegation"] as? Object)
    let backend = try #require(delegation["responses"] as? Object)
    #expect(backend["model"] as? String == "gpt-6.1-terra")
    #expect((backend["instructions"] as? String)?.contains(Prompt.desktop) == true)
    let tools = try #require(backend["tools"] as? [Object])
    #expect(tools.compactMap { $0["name"] as? String } == ["act", "look", "stop"])
    #expect(LiveBrain.risky("Send an email to test@example.com saying hi"))
    #expect(!LiveBrain.risky("Open Notes and write hello."))
}

@Test func productPromptExcludesTrialHabits() throws {
    func instructions(_ config: Object) throws -> String {
        let delegation = try #require(config["delegation"] as? Object)
        let backend = try #require(delegation["responses"] as? Object)
        return try #require(backend["instructions"] as? String)
    }

    let plain = try instructions(Prompt.config())
    #expect(plain == Prompt.desktop)
    #expect(plain.split(separator:"\n").count == 12)
    #expect(plain.contains("Never ask twice for an unchanged retry"))
    #expect(plain.contains("Keep authorization within the named recipient, content and scope"))
    #expect(plain.contains("website permission") && plain.contains("system permission"))
    for hint in ["DONE", "BLOCKED", "return", "scroll", "cmd+n", "cmd+shift+n", "private window", "new items", "Safari", "Privacy mask"] {
        #expect(!plain.localizedCaseInsensitiveContains(hint))
    }
    let trial = try instructions(Prompt.config(context: "Test context"))
    #expect(trial == plain + "\nTest context")
}

@MainActor private final class ClickSink: EventPoster {
    var events: [OSEvent] = []
    var onFirstPost: (() -> Void)?
    func post(_ event: OSEvent) throws {
        events.append(event)
        if events.count == 1 { onFirstPost?() }
    }
}

@MainActor @Test func takeoverBeforeFirstFramePausesOnce() throws {
    let log = Playback()
    let sink = ClickSink()
    let executor = TandemInput.Executor(testSink: sink)
    let session = Loop(executor: executor, log: log)
    var stops: [String] = []
    session.onStop = { stops.append($0) }
    try session.checkInput()
    executor.observe(.init(kind: .mouseDown, time: 1))
    // The first-frame check wins the race. The monitor runs second.
    for _ in 0..<2 {
        #expect(throws: InputFailure.interrupted) { try session.checkInput() }
    }
    #expect(stops == ["Interrupted by user input"])
    #expect(log.rows.count == 1)
    #expect(log.rows.first?["type"] as? String == "stop")
    #expect(log.rows.first?["reason"] as? String == stops.first)
    #expect(sink.events.isEmpty)
}

@MainActor @Test func sessionLogsStartAndFirstStopControls() {
    let log = Playback()
    let session = Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:log,startControl:.bubble)
    session.logStart(seconds:60,denyRisky:false)
    session.stop("Stopped",control:.button)
    session.stop("Stopped",control:.menu)
    #expect(log.rows.compactMap { $0["type"] as? String } == ["start","stop"])
    #expect(log.rows.compactMap { $0["control"] as? String } == ["bubble","button"])
    let other = Playback()
    let fromShortcut = Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:other,startControl:.shortcut)
    fromShortcut.logStart(seconds:60,denyRisky:false)
    fromShortcut.stop("Stopped by shortcut",control:.globalShortcut)
    #expect(other.rows.compactMap { $0["control"] as? String } == ["shortcut","globalShortcut"])
}

@MainActor @Test func explicitStopWinsOverLateFrameCheck() {
    let log = Playback()
    let session = Loop(executor: TandemInput.Executor(testSink: ClickSink()), log: log)
    var stops: [String] = []
    session.onStop = { stops.append($0) }
    session.stop("Stopped by button")
    #expect(throws: InputFailure.interrupted) { try session.checkInput() }
    #expect(stops == ["Stopped by button"])
    #expect(log.rows.count == 1)
}

@MainActor @Test func sendButtonRequiresConfirmationBeforePosting() async throws {
    let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 756, heightPt: 491, scale: 2)
    let mapping = Mapping(shotW: 1512, shotH: 982, display: display)
    // Substitute only the local hit test and event sink. The model supplies
    // coordinates without a label or a needs_confirmation hint.
    let button = NSButton(title: "Send", target: nil, action: nil)
    button.frame = CGRect(x: 24, y: 16, width: 80, height: 32)
    let sink = ClickSink()
    let executor = TandemInput.Executor(testSink: sink)
    let bridge = ToolBridge(executor: executor, layout: { [display] }, front: { 42 }, sendLike: { point in
        button.frame.contains(point) && DesktopSafety.sendLikeLabel(button.title)
    })
    #expect(!DesktopSafety.sendLikeLabel("Sender"))
    bridge.record(id: "f_1", mapping: mapping)
    let fake = Playback()
    let call = #"{"type":"response.output_item.done","item":{"type":"function_call","name":"act","call_id":"c","arguments":"{\"frame_id\":\"f_1\",\"commands\":[{\"do\":\"click\",\"x\":128,\"y\":64}]}"}}"#
    for line in [#"{"type":"session.started"}"#, call] { fake.stream.yield(Data(line.utf8)) }
    fake.close()
    var decisions = 0
    let brain = LiveBrain(transport: fake, log: fake, capture: fake.shot, execute: { act, approved in
        let batch = await bridge.run(act, confirmed: approved)
        #expect(batch.results == [.confirm])
        #expect(batch.results.first?.status == "needs_confirmation")
        return batch
    }, confirm: { _ in
        decisions += 1
        #expect(sink.events.isEmpty)
        return false
    })
    brain.endOnRefusal = true   // As a harness run does. The app keeps the session.
    let result = try await brain.run {}
    #expect(result == "REFUSED")
    #expect(brain.acts == 1)
    #expect(decisions == 1)
    #expect(sink.events.isEmpty)
    #expect(bridge.lastClick == nil)
}

@Test func detailedScreenFitsChannelWithoutChangingCoordinates() throws {
    let width = 1512, height = 982
    let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    // A deterministic high-detail region plus a plain background.
    let pixels = try #require(ctx.data).assumingMemoryBound(to: UInt32.self)
    var x: UInt32 = 7
    for index in 0..<(width * height / 4) {
        x = x &* 1664525 &+ 1013904223
        pixels[index] = x
    }
    let image = try #require(ctx.makeImage())
    let original = try #require(NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8]))
    #expect(original.count > 180 * 1024)
    let jpeg = try Capture.jpegForChannel(image)
    let decoded = try #require(NSBitmapImageRep(data: jpeg))
    #expect(decoded.pixelsWide == width)
    #expect(decoded.pixelsHigh == height)
    let frame = Frame(id: "f_2", bounds: CGRect(x: 0, y: 0, width: width, height: height), width: width, height: height)
    let output = try Model.live.picture(frame, jpeg: jpeg, result: ["results": [["status": "succeeded"]]], callID: "c")
    let event = try #require(output.first)
    let data = try JSONSerialization.data(withJSONObject: event, options: [.withoutEscapingSlashes])
    #expect(data.count < 256 * 1024)
}

@Test func quietFramesRequireThreeSmallDifferences() {
    var tracker = QuietFrames()
    var pixels = Array(repeating: UInt32(8), count: 2000)
    #expect(tracker.observe(pixels) == false)
    #expect(tracker.observe(pixels) == false)
    pixels[50] = 1
    #expect(tracker.observe(pixels) == false)
    #expect(tracker.observe(pixels) == true)
    #expect(tracker.cadence == .milliseconds(100))
    pixels[0...2] = [1, 2, 3]
    #expect(tracker.observe(pixels) == false)
    #expect(tracker.cadence == .milliseconds(50))
    #expect(tracker.observe(pixels) == false)
    #expect(tracker.observe(pixels) == false)
    #expect(tracker.observe(pixels) == true)
    #expect(tracker.observe([]) == false)
}

@Test func completionChecksLatestActionAndEvidence() {
    var p = Progress()
    let act = Act(frameID:"a",commands:[.type("value")])
    #expect(p.problem != nil)
    p.observe(BatchResult([.failed]),act:act,frame:"b",stable:true)
    p.observe(BatchResult([]),act:nil,frame:"c",stable:true,look:true)
    #expect(p.problem != nil)
    p.observe(BatchResult([.ok]),act:act,frame:"d",stable:false)
    #expect(p.problem != nil)
    p.observe(BatchResult([]),act:nil,frame:"e",stable:true,look:true)
    #expect(p.problem == nil)
}

@Test func switchingAppsDoesNotRepeatOrClearAnUnverifiedSubmission() {
    var progress = Progress()
    let send = Act(frameID:"a",commands:[.key(["return"])])
    progress.observe(BatchResult([.ok]),act:send,frame:"b",stable:true,approved:true)
    let open = Act(frameID:"b",commands:[.openApp("Browser")])
    #expect(progress.refusal(open) == nil)
    #expect(progress.refusal(Act(frameID:"b",commands:[.key(["return"]),.openApp("Browser")])) != nil)
    progress.observe(BatchResult([.ok]),act:open,frame:"c",stable:true)
    #expect(progress.refusal(Act(frameID:"c",commands:[.key(["return"])])) != nil)
    progress.observe(BatchResult([]),act:nil,frame:"d",stable:true,look:true)
    #expect(progress.refusal(Act(frameID:"d",commands:[.key(["return"])])) == nil)
}

@Test func boundRetriesAndRequireNewLookForConsequences() {
    var p = Progress()
    let key = Command.key(["return"])
    let act = Act(frameID:"a",commands:[key])
    #expect(p.refusal(act) == nil)
    #expect(p.refusal(Act(frameID:"b",commands:[.wait(100),key])) == nil)
    #expect(p.refusal(act) == nil)
    #expect(p.refusal(act) != nil)
    var q = Progress()
    q.observe(BatchResult([.ok]),act:act,frame:"b",stable:true,approved:true)
    #expect(q.refusal(act) != nil)
    q.observe(BatchResult([]),act:nil,frame:"c",stable:false,look:true)
    #expect(q.refusal(Act(frameID:"c",commands:[key])) != nil)
    q.observe(BatchResult([]),act:nil,frame:"d",stable:true,look:true)
    #expect(q.refusal(Act(frameID:"d",commands:[key])) == nil)
    var w = Progress()
    for _ in 0..<3 { #expect(w.refusal(Act(frameID:"a",commands:[.wait(50)])) == nil) }
    #expect(w.refusal(Act(frameID:"a",commands:[.wait(50)])) != nil)
}

@MainActor @Test func rejectedCompletionRequestsNewEvidence() async throws {
    let fake = Playback()
    for line in [#"{"type":"session.started"}"#, #"{"type":"response.output_text.done","text":"DONE"}"#,
                 #"{"type":"response.completed"}"#, #"{"type":"response.output_text.done","text":"Still loading."}"#,
                 #"{"type":"response.completed"}"#] { fake.stream.yield(Data(line.utf8)) }
    fake.close()
    let brain = LiveBrain(transport:fake,log:fake,settle:{ false },capture:fake.shot,
                          execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    #expect(try await brain.run {} == "Still loading.")
    #expect(fake.rows.filter { $0["type"] as? String == "completion_rejected" }.count == 1)
    #expect(fake.rows.contains { $0["screen_changing"] as? Bool == true })
    #expect(fake.sent.contains { $0["type"] as? String == "response.create" })
}

@Test func toolMechanicsAndSettings() throws {
    func backend(_ settings: ModelSettings) throws -> Object {
        let delegation = try #require(Prompt.config(settings: settings)["delegation"] as? Object)
        return try #require(delegation["responses"] as? Object)
    }
    let current = try backend(.init())
    let previous = try backend(.init(effort:.low, maxOutputTokens:512))
    #expect(current["max_output_tokens"] as? Int == 4096)
    #expect((current["reasoning"] as? Object)?["effort"] as? String == "medium")
    #expect(previous["max_output_tokens"] as? Int == 512)
    #expect((previous["reasoning"] as? Object)?["effort"] as? String == "low")
    let act = try #require((current["tools"] as? [Object])?.first)
    let info = try #require(act["description"] as? String)
    for term in ["1 to 3", "Group independent, reversible single left clicks", "Separate dependent clicks and double-clicks",
                 "open_app", "waits", "return", "screen_changing"] {
        #expect(info.contains(term))
    }
    let schema = try #require(act["parameters"] as? Object)
    let fields = try #require(schema["properties"] as? Object)
    #expect((fields["review"] as? Object)?["enum"] as? [String] == ["routine_send","explicit"])
    #expect((fields["review_seconds"] as? Object)?["enum"] as? [Int] == [0,5,6,7,8,9,10])
    let commands = try #require(fields["commands"] as? Object)
    let items = try #require(commands["items"] as? Object)
    let variants = try #require(items["anyOf"] as? [Object])
    #expect(variants.count == 6)
    for (v, term) in zip(variants, ["frame_id","40 units","focused","cmd+minus","by name","5000"]) {
        #expect((v["description"] as? String)?.contains(term) == true)
    }
}

@Test func destructiveShortcuts() throws {
    for chord in ["backspace","delete","forwarddelete","option+backspace","return"] {
        #expect(!LiveBrain.requiresConfirmation(try #require(Keys.parseCombo(chord))))
    }
    for chord in ["cmd+return","rightcmd+enter","cmd+delete","command+backspace","cmd+forwarddelete"] {
        #expect(LiveBrain.requiresConfirmation(try #require(Keys.parseCombo(chord))))
    }
}

@MainActor @Test(arguments:[true,false]) func silenceAfterResult(silent:Bool) async throws {
    let fake = Playback()
    let clock = ManualClock()
    let brain = LiveBrain(transport:fake, log:fake, silenceDelay:.milliseconds(300),
                          capture:fake.shot, execute:{ _,_ in BatchResult([]) }, confirm:{ _ in false })
    for line in [#"{"type":"session.started"}"#,
                 #"{"type":"response.output_item.done","item":{"type":"function_call","name":"look","call_id":"a","arguments":"{}"}}"#,
                 #"{"type":"response.completed"}"#, #"{"type":"response.created"}"#,
                 #"{"type":"response.output_item.done","item":{"type":"reasoning"}}"#] {
        fake.stream.yield(Data(line.utf8))
    }
    brain.clock = clock
    if !silent { fake.stream.yield(Data(#"{"type":"response.output_text.delta","delta":"Hi"}"#.utf8)) }
    fake.stream.yield(Data(#"{"type":"session.output_transcript.delta","delta":"barrier"}"#.utf8))
    let run = Task { try await brain.run {} }
    for _ in 0..<5000 where !fake.rows.contains(where:{ $0["delta"] as? String == "barrier" }) { await Task.yield() }
    try #require(fake.rows.contains { $0["delta"] as? String == "barrier" })
    #expect(fake.captures == 2)
    clock.advance(.milliseconds(299))
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == 1)
    clock.advance(.milliseconds(1))
    if silent {
        for _ in 0..<5000 where !fake.rows.contains(where:{ $0["type"] as? String == "silence_retry" }) { await Task.yield() }
    }
    fake.stream.yield(Data(#"{"type":"response.output_text.done","text":"Plain result."}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    fake.close()
    #expect(try await run.value == "Plain result.")
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == (silent ? 2 : 1))
    #expect(fake.rows.filter { $0["type"] as? String == "silence_retry" }.count == (silent ? 1 : 0))
}

@MainActor @Test func explicitConfirmationStillStopsAnOrdinaryKey() async throws {
    let fake = Playback()
    for event in [#"{"type":"session.started"}"#,
                  #"{"type":"response.output_item.done","item":{"type":"function_call","name":"act","call_id":"a","arguments":"{\"frame_id\":\"f_1\",\"needs_confirmation\":true,\"commands\":[{\"do\":\"key\",\"chord\":\"backspace\"}]}"}}"#] {
        fake.stream.yield(Data(event.utf8))
    }
    fake.close()
    let brain = LiveBrain(transport:fake, log:fake, capture:fake.shot,
                          execute:{ _,_ in Issue.record("Unapproved key"); return BatchResult([]) },
                          confirm:{ _ in false })
    brain.endOnRefusal = true   // As a harness run does. The app keeps the session.
    #expect(try await brain.run {} == "REFUSED")
}

@MainActor @Test func spokenAndTypedTurnsShareOneTransport() async throws {
    let fake = Playback()
    let events = #"""
    {"type":"session.started"}
    {"type":"response.output_text.done","text":"one"}
    {"type":"response.completed"}
    {"type":"session.input_transcript.delta","delta":"follow-up"}
    {"type":"response.output_text.done","text":"two"}
    {"type":"response.completed"}
    """#
    for line in events.split(separator:"\n") { fake.stream.yield(Data(line.utf8)) }
    fake.close()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in BatchResult([])},confirm:{_ in false})
    var heard = 0, answers: [String] = []
    brain.onSpeech = { heard += 1 }
    brain.onAnswer = { answers.append($0) }
    do { _ = try await brain.run { try await brain.submit("initial") } }
    catch { #expect(String(describing:error) == "Session closed") }
    #expect(heard == 1 && answers == ["one","two"])
    #expect(fake.captures == 3)
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == 1)
}

// The typed request comes just inside or just outside the four quiet seconds after the voice's reply.
// Inside, it replaces the spoken words. Outside, they have already been handed over once.
@MainActor @Test(arguments:[false,true]) func directVoiceAnswerAndTypedFollowUp(late: Bool) async throws {
    let fake = Playback(), clock = ManualClock()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in BatchResult([])},confirm:{_ in false})
    brain.clock = clock
    var direct = "", answers = [String]()
    brain.onVoiceReply = { direct = $0 }
    brain.onAnswer = { answers.append($0) }
    let events = #"""
    {"type":"session.started"}
    {"type":"session.input_transcript.delta","delta":"one question"}
    {"type":"session.output_transcript.delta","delta":"Direct"}
    {"type":"session.input_transcript.delta","delta":" "}
    {"type":"session.output_transcript.delta","delta":" reply"}
    """#
    for line in events.split(separator:"\n") { fake.stream.yield(Data(line.utf8)) }
    let run = Task { try await brain.run {} }
    func rows(_ type: String) -> Int { fake.rows.filter { $0["type"] as? String == type }.count }
    // Each piece of the reply restarts the wait, so both must have been read. Real time plays no part.
    for _ in 0..<5000 where rows("session.output_transcript.delta") < 2 || !clock.waiting(in:.seconds(4)) { await Task.yield() }
    try #require(rows("session.output_transcript.delta") == 2 && clock.waiting(in:.seconds(4)))
    // Nothing was delegated, so nothing stands behind the reply and it is not shown.
    #expect(rows("voice_reply_withheld") == 1)
    clock.advance(.milliseconds(3999))
    for _ in 0..<200 { await Task.yield() }
    #expect(rows("voice_handoff") == 0 && fake.captures == 1)
    if late {
        clock.advance(.milliseconds(2))
        for _ in 0..<5000 where rows("voice_handoff") == 0 { await Task.yield() }
        for _ in 0..<200 { await Task.yield() }
        #expect(rows("voice_handoff") == 1 && fake.captures == 2)
    }
    try await brain.submit("follow-up")
    clock.advance(.seconds(10))
    for _ in 0..<200 { await Task.yield() }
    let remainder = #"""
    {"type":"session.delegation.created"}
    {"type":"session.output_transcript.delta","delta":"Working"}
    {"type":"response.output_text.done","text":"Answer"}
    {"type":"response.completed"}
    """#
    for line in remainder.split(separator:"\n") { fake.stream.yield(Data(line.utf8)) }
    fake.close()
    _ = try? await run.value
    #expect(direct.isEmpty && rows("voice_reply_withheld") == 1)
    #expect(answers == ["Answer"] && fake.captures == (late ? 3 : 2))
    #expect(rows("voice_handoff") == (late ? 1 : 0))     // In time, the typed request replaced the words.
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == (late ? 2 : 1))
}

// A request that only looks gets a warning at call 49. At call 97 that request ends.
// The session stays open and takes the next request.
@MainActor @Test(arguments:[true,false]) func stalledRequestEndsAloneAndTheSessionGoesOn(typed: Bool) async throws {
    let fake = Playback()
    var acts = 0, stalls = 0
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in acts += 1; return BatchResult([.ok])},confirm:{_ in false})
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    func look(_ id: Int) {
        emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"look","call_id":"\#(id)","arguments":"{}"}}"#)
        emit(#"{"type":"response.completed"}"#)
    }
    func results() -> [Object] { fake.rows.filter { $0["type"] as? String == "result" } }
    var answers = [String]()
    brain.onAnswer = { answers.append($0) }
    brain.onStalled = { stalls += 1 }
    let run = Task { try await brain.run {} }
    defer { fake.close(); run.cancel() }
    emit(#"{"type":"session.started"}"#)
    if typed { try await brain.submit("Keep checking") }
    else { emit(#"{"type":"session.input_transcript.delta","delta":"Keep checking"}"#) }
    for i in 1...96 { look(i) }
    for _ in 0..<20000 where results().count < 96 { await Task.yield() }
    try #require(results().count == 96)
    // Call 49 carries the warning. Nothing has ended yet.
    #expect((results()[48]["checkpoint"] as? String)?.contains("changed nothing") == true)
    #expect(answers.isEmpty && stalls == 0)
    look(97)
    for _ in 0..<5000 where answers.isEmpty { await Task.yield() }
    #expect(answers == [LiveBrain.stalledAnswer] && stalls == 1 && brain.currentRequest.isEmpty)
    #expect(fake.rows.contains { $0["type"] as? String == "interrupted_call" && $0["reason"] as? String == "no_progress" })
    // The same session takes new work, and a late call from the ended request does nothing.
    try await brain.submit("Type a line")
    let arg: Object = ["frame_id":"f_\(fake.captures)","commands":[["do":"type","text":"line"]]]
    let item: Object = ["type":"function_call","call_id":"new","name":"act",
                        "arguments":String(decoding:try JSONSerialization.data(withJSONObject:arg),as:UTF8.self)]
    fake.stream.yield(try JSONSerialization.data(withJSONObject:["type":"response.output_item.done","item":item] as Object))
    for _ in 0..<5000 where acts == 0 { await Task.yield() }
    #expect(acts == 1)
}

// A run without the app (the harness) has one request, so the same stall ends the run.
@MainActor @Test func stalledHarnessRunStillEnds() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in BatchResult([])},confirm:{_ in false})
    fake.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    for id in 1...97 {
        fake.stream.yield(Data(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"look","call_id":"\#(id)","arguments":"{}"}}"#.utf8))
        fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    }
    fake.close()
    do { _ = try await brain.run {}; Issue.record("Expected the run to end") }
    catch { #expect(String(describing:error) == "Tool limit reached") }
}

// Past 48 calls the work carries on after a checkpoint, as long as something
// was done in that window. A window of looking only still ends the request.
@MainActor @Test func workContinuesPastFortyEightCallsAfterACheckpoint() async throws {
    let fake = Playback()
    var acts = 0
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in acts += 1; return BatchResult([.ok])},confirm:{_ in false})
    var answers = [String]()
    brain.onAnswer = { answers.append($0) }
    let run = Task { try await brain.run {} }
    defer { fake.close(); run.cancel() }
    try await brain.submit("Fill one hundred rows")
    for i in 1...100 {
        // Each row has its own text, as real work does. The same batch four times is stopped elsewhere.
        let arg: Object = ["frame_id":"f_\(fake.captures)","commands":[["do":"type","text":"row \(i)"]]]
        let item: Object = ["type":"function_call","call_id":"row\(i)","name":"act",
                            "arguments":String(decoding:try JSONSerialization.data(withJSONObject:arg),as:UTF8.self)]
        fake.stream.yield(try JSONSerialization.data(withJSONObject:["type":"response.output_item.done","item":item] as Object))
        for _ in 0..<5000 where acts < i { await Task.yield() }
        try #require(acts == i)
        fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
        for _ in 0..<50 { await Task.yield() }
    }
    fake.stream.yield(Data(#"{"type":"response.output_text.done","text":"All rows filled"}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    for _ in 0..<5000 where answers.isEmpty { await Task.yield() }
    #expect(answers == ["All rows filled"])
    #expect(acts == 100)
    #expect(brain.checkpoints == 2)
    let notes = fake.rows.filter { $0["type"] as? String == "result" && $0["checkpoint"] != nil }
    #expect(notes.compactMap { $0["call_id"] as? String } == ["row49","row97"])
}

// A typed or late-arriving request longer than 2,048 characters reaches the model whole.
@MainActor @Test func longRequestsAndLateCorrectionsAreKeptWhole() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in BatchResult([.ok])},confirm:{_ in false})
    let run = Task { try await brain.run {} }
    defer { fake.close(); run.cancel() }
    let long = String(repeating:"word ",count:1000) + "and the last word is ZEBRA"
    try await brain.submit(long)
    #expect(brain.currentRequest == long)
    // A spoken correction that arrives in pieces after 2,048 characters is kept too.
    fake.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    let piece = String(repeating:"more ",count:100)
    for _ in 0..<10 {
        fake.stream.yield(try JSONSerialization.data(withJSONObject:["type":"session.input_transcript.delta","delta":piece]))
    }
    fake.stream.yield(try JSONSerialization.data(withJSONObject:["type":"session.input_transcript.delta","delta":"finally QUAGGA"]))
    for _ in 0..<5000 where !brain.currentRequest.hasSuffix("QUAGGA") { await Task.yield() }
    #expect(brain.currentRequest.count > 5000 && brain.currentRequest.hasSuffix("finally QUAGGA"))
}

// Codex's case: 2,000 sentences, then one correction. The correction is the part that must survive.
@MainActor @Test(arguments:[true,false]) func lastCorrectionSurvivesAVeryLongRequest(typed: Bool) async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in BatchResult([])},confirm:{_ in false})
    let tail = "Correction: export just the final invoice and leave the others untouched."
    let body = String(repeating:"Work on the invoices in this window. ",count:2000)
    let run = Task { try await brain.run {} }
    defer { fake.close(); run.cancel() }
    if typed {
        try await brain.submit(body + tail)
        // Typed words reach the service whole.
        let sent = fake.sent.compactMap { $0["item"] as? Object }.compactMap { $0["content"] as? [Object] }.flatMap { $0 }.compactMap { $0["text"] as? String }
        #expect(sent.contains { $0.contains(body + tail) })
        #expect(brain.currentRequest == body + tail)
    } else {
        for part in [body,tail] {
            fake.stream.yield(try JSONSerialization.data(withJSONObject:["type":"session.input_transcript.delta","delta":part]))
        }
        for _ in 0..<5000 where !brain.currentRequest.hasSuffix(tail) { await Task.yield() }
        // The local copy says where words were left out, and logs it.
        #expect(brain.currentRequest.hasPrefix("Work on the invoices") && brain.currentRequest.contains("left out of this copy"))
        #expect(fake.rows.contains { $0["type"] as? String == "request_copy_shortened" })
    }
    #expect(brain.currentRequest.hasSuffix(tail))
    _ = try brain.pause()
    brain.resume()
    try await brain.reassess()
    let notes = fake.sent.compactMap { $0["item"] as? Object }.compactMap { $0["content"] as? [Object] }.flatMap { $0 }
        .compactMap { $0["text"] as? String }.filter { $0.contains("previous_request") }
    let note = try #require(notes.last)
    #expect(note.contains(tail) && note.contains("left out of this copy") && note.count < 40_000)
}

// Past the typed limit nothing is sent and nothing is cut.
@MainActor @Test func overLongTypedRequestIsRefusedWhole() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in BatchResult([])},confirm:{_ in false})
    let before = fake.sent.count
    await #expect(throws:SessionIssue.requestTooLong) { try await brain.submit(String(repeating:"a ",count:100_001)) }
    #expect(fake.sent.count == before && brain.currentRequest.isEmpty)
}


@Test func microphoneMuteSurvivesConfirmation() {
    var audio = SessionAudio()
    for muted in [false,true] {
        audio.muted = muted
        #expect(audio.input == !muted && audio.output)
        audio.confirming = true
        #expect(!audio.input && !audio.output)
        audio.confirming = false
        #expect(audio.input == !muted && audio.output)
    }
}

// The second half of step 8 matters: the next turn must still belong to
// the original session. No API, desktop, keychain or physical input here.
@MainActor private func playbackAction(_ id: String, frame: String, review: Bool = false) throws -> Data {
    let arg: Object = ["frame_id":frame, "needs_confirmation":review,
                       "commands":[["do":"type","text":"old batch"]]]
    let item: Object = ["type":"function_call","call_id":id,"name":"act",
                        "arguments":String(decoding:try JSONSerialization.data(withJSONObject:arg),as:UTF8.self)]
    return try JSONSerialization.data(withJSONObject:["type":"response.output_item.done","item":item] as Object)
}

@MainActor @Test(arguments:[true,false]) func sameConversationAfterTakeover(typed: Bool) async throws {
    let fake = Playback(), sink = ClickSink()
    let executor = TandemInput.Executor(testSink:sink)
    let loop = Loop(executor:executor,log:fake)
    let bridge = ToolBridge(executor:executor)
    var pauses = [String](), stops = [String](), executed = [String]()
    loop.onPause = { pauses.append($0) }
    loop.onStop = { stops.append($0) }
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ act,_ in
        executed.append(act.frame_id)
        if executed.count == 1 {
            executor.observe(.init(kind:.keyDown,keyCode:7,time:1))
            try loop.checkInput()
        }
        return BatchResult([.ok])
    },confirm:{ _ in Issue.record("An expired action reached confirmation"); return false })
    let task = "In TextEdit type 1 to 20"
    fake.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    if !typed {
        for part in ["In TextEdit"," ","type 1 to 20"] {
            fake.stream.yield(try JSONSerialization.data(withJSONObject:["type":"session.input_transcript.delta","delta":part]))
        }
    }
    let first = typed ? "f_2" : "f_1"
    let original = try playbackAction("original",frame:first)
    fake.stream.yield(original)
    fake.stream.yield(original)
    fake.stream.yield(try playbackAction("queued",frame:first,review:true))
    let run = Task { try await brain.run {
        loop.enableTakeover(brain,bridge:bridge)
        loop.logStart(seconds:300,denyRisky:false)
        if typed { try await loop.submit(task) }
    } }
    for _ in 0..<2000 where fake.rows.filter({ $0["type"] as? String == "interrupted_call" }).count < 2 {
        await Task.yield()
    }
    #expect(pauses == [task])
    #expect(loop.paused && brain.paused && stops.isEmpty)
    #expect(throws: InputFailure.interrupted) { try loop.checkInput() }
    #expect(pauses.count == 1)
    let before = fake.captures
    #expect(loop.resume(control:.bubble))
    #expect(!loop.resume(control:.bubble))
    fake.stream.yield(try playbackAction("late",frame:first))
    if typed { try await loop.submit("Continue") }
    else { fake.stream.yield(Data(#"{"type":"session.input_transcript.delta","delta":"Continue"}"#.utf8)) }
    let fresh = "f_\(before + 1)"
    fake.stream.yield(try playbackAction("invalidated",frame:first,review:true))
    fake.stream.yield(try playbackAction("next",frame:fresh))
    fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.output_text.done","text":"Checked"}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    fake.close()
    #expect(try await run.value == "Checked")
    #expect(executed == [first,fresh])
    #expect(fake.captures == before + 2)
    let rows = fake.rows.compactMap { $0["type"] as? String }
    #expect(rows.filter { ["start","pause","resume","stop"].contains($0) } == ["start","pause","resume"])
    let metadata = fake.rows.compactMap { $0["takeover"] as? Object }
    #expect(metadata.compactMap { $0["previous_request"] as? String } == [task])
    let outputs = fake.sent.compactMap { ($0["item"] as? Object)?["call_id"] as? String }
    #expect(outputs == ["original","queued","late","invalidated","next"])
    #expect(sink.events.isEmpty && executor.heldCount == 0)
    loop.stop(control:.button)
}

@MainActor @Test func stopDuringTakeoverCancelsApproval() async throws {
    let fake = Playback(), sink = ClickSink()
    let executor = TandemInput.Executor(testSink:sink)
    let loop = Loop(executor:executor,log:fake)
    var stops = [String]()
    loop.onPause = { _ in }
    loop.onStop = { stops.append($0) }
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
        Issue.record("Late approval posted"); return BatchResult([.ok])
    },confirm:{ _ in
        executor.observe(.init(kind:.mouseDown,time:1))
        try? loop.checkInput()
        return true
    })
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    fake.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    fake.stream.yield(try playbackAction("old",frame:"f_1",review:true))
    let run = Task { try await brain.run {} }
    for _ in 0..<2000 where !loop.paused { await Task.yield() }
    #expect(loop.paused && stops.isEmpty)
    loop.stop("Stopped",control:.button)
    #expect(!loop.resume(control:.bubble))
    _ = try? await run.value
    #expect(stops == ["Stopped"])
    #expect(fake.captures == 1)
    #expect(fake.sent.filter { ($0["item"] as? Object)?["call_id"] as? String == "old" }.count == 1)
    #expect(!fake.sent.contains { $0["type"] as? String == "response.create" })
    #expect(sink.events.isEmpty)
}

@MainActor @Test func takeoverDuringRefreshKeepsOriginalTaskAndMute() async throws {
    let fake = Playback(), sink = ClickSink()
    let executor = TandemInput.Executor(testSink:sink)
    let loop = Loop(executor:executor,log:fake)
    let task = "In TextEdit type 1 to 20"
    var pauses = [String]()
    loop.onPause = { pauses.append($0) }
    var interruptRefresh = false
    let brain = LiveBrain(transport:fake,log:fake,settle:{
        if interruptRefresh {
            interruptRefresh = false
            executor.observe(.init(kind:.mouseMove,time:2))
            try loop.checkInput()
        }
        return true
    },capture:fake.shot,execute:{ _,_ in
        Issue.record("An old action was replayed")
        return BatchResult([.ok])
    },confirm:{ _ in false })
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    loop.setMicrophoneMuted(true)
    fake.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    let result = try await brain.run {
        try await loop.submit(task)
        executor.observe(.init(kind:.mouseMove,time:1))
        #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
        #expect(loop.resume(control:.quiet))
        interruptRefresh = true
        try await loop.reassess()
        #expect(loop.paused && brain.paused && fake.captures == 2)
        #expect(loop.resume(control:.quiet))
        try await loop.reassess()
        try await loop.reassess()
        #expect(fake.captures == 3 && loop.microphoneMuted)
        // Deliver a stale frame in the resumed turn. Preloading the stream
        // races the reader and can instead exercise old-epoch cancellation.
        fake.stream.yield(try playbackAction("late",frame:"f_2"))
        fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
        fake.stream.yield(Data(#"{"type":"response.output_text.done","text":"Already complete"}"#.utf8))
        fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
        fake.close()
    }
    #expect(result == "Already complete")
    #expect(pauses == [task,task])
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == 3)
    let contents = fake.sent.compactMap { ($0["item"] as? Object)?["content"] as? [Object] }
    let frame = try #require(contents.last)
    #expect(frame.last?["type"] as? String == "input_image")
    let label = try #require(frame.first?["text"] as? String)
    let payload = try #require(JSONSerialization.jsonObject(with:Data(label.utf8)) as? Object)
    #expect(payload["frame_id"] as? String == "f_3")
    #expect((payload["takeover"] as? Object)?["previous_request"] as? String == task)
    #expect(sink.events.isEmpty)
    loop.stop(control:.button)
    #expect(!loop.resume(control:.quiet))
}


@MainActor @Test func interruptedCallsStillCountTowardLimit() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
        Issue.record("Stale act executed")
        return BatchResult([])
    },confirm:{ _ in false })
    try await brain.submit("Work")
    try brain.pause()
    brain.resume()
    try await brain.reassess() // 1
    // Two windows of 48 with nothing done end a harness run.
    for i in 2...97 { fake.stream.yield(try playbackAction("stale\(i)",frame:"f_1")) }
    fake.close()
    do { _ = try await brain.run {}; Issue.record("Expected tool limit") }
    catch { #expect(String(describing:error) == "Tool limit reached") }
    let outputs = fake.sent.compactMap { $0["item"] as? Object }.compactMap { $0["output"] as? [Object] }
    let labels = try outputs.compactMap { try JSONSerialization.jsonObject(
        with: Data(($0.first?["text"] as? String ?? "{}").utf8)) as? Object }
    #expect(labels.filter { $0["reason"] as? String == "stale_frame" }.count == 95)
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == 97)
    #expect(fake.captures == 2)
}

@MainActor @Test func quietRechecksConsumeBudgetBeforeCapture() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                          execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    try await brain.submit("Work")
    for _ in 1...96 {
        try brain.pause()
        brain.resume()
        try await brain.reassess()
    }
    try brain.pause()
    brain.resume()
    do { try await brain.reassess(); Issue.record("Recheck exceeded two windows") }
    catch { #expect(String(describing:error) == "Tool limit reached") }
    #expect(fake.captures == 97)
}

@MainActor @Test func lateResponseAfterRecheckIsDiscarded() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                          execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    var answers = [String]()
    brain.onAnswer = { answers.append($0) }
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    emit(#"{"type":"response.created","response":{"id":"old"}}"#)
    emit(#"{"type":"response.output_text.done","text":"old draft"}"#)
    let run = Task { try await brain.run {} }
    defer { fake.close(); run.cancel() }
    for _ in 0..<5000 where fake.rows.isEmpty { await Task.yield() }
    try #require(!fake.rows.isEmpty)
    try brain.pause()
    brain.resume()
    try await brain.reassess()
    emit(#"{"type":"response.output_item.done","item":{"type":"function_call","call_id":"late","name":"look","arguments":"{}"}}"#)
    emit(#"{"type":"response.completed","response":{"id":"old"}}"#)
    emit(#"{"type":"response.created","response":{"id":"new"}}"#)
    emit(#"{"type":"response.output_text.done","response_id":"old","text":"wrong"}"#)
    emit(#"{"type":"response.completed","response":{"id":"old"}}"#)
    emit(#"{"type":"response.output_text.done","text":"new"}"#)
    emit(#"{"type":"response.completed","response":{"id":"new"}}"#)
    fake.close()
    _ = try? await run.value
    #expect(fake.captures == 1 && answers == ["new"])
    #expect(fake.rows.contains { $0["type"] as? String == "response_retired" })
    #expect(!fake.sent.contains { $0["type"] as? String == "response.cancel" })
}

@MainActor @Test func modelStopPreemptsActiveBatchAndKeepsConversation() async throws {
    let fake = Playback(), sink = ClickSink()
    let executor = TandemInput.Executor(testSink:sink,waitForInterruption:true)
    let loop = Loop(executor:executor,log:fake)
    var answers = [String](), actions = 0
    loop.onAnswer = { answers.append($0) }
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
        actions += 1
        let ticket = executor.generation
        let map = Mapping(shotW:100,shotH:100,display:DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1))
        try await executor.execute(.key(["cmd","a"]),mapping:map,ticket:ticket)
        return BatchResult([.ok])
    },confirm:{ _ in false })
    brain.onAnswer = loop.onAnswer
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    let run = Task { try await brain.run {} }
    defer { loop.stop(); fake.close(); run.cancel() }
    try await loop.submit("Work")
    let queued = try playbackAction("queued",frame:"f_1")
    let late = try playbackAction("late",frame:"f_1")
    let stop = Data(#"{"type":"response.event","event":{"type":"response.output_item.done","item":{"type":"function_call","name":"stop","arguments":"{}","call_id":"halt"}}}"#.utf8)
    sink.onFirstPost = {
        fake.stream.yield(queued)
        fake.stream.yield(stop)
        fake.stream.yield(stop)
        fake.stream.yield(late)
        fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    }
    fake.stream.yield(try playbackAction("first",frame:"f_1"))
    for _ in 0..<5000 where answers.isEmpty { await Task.yield() }
    #expect(answers == ["Stopped by request"])
    #expect(actions == 1 && executor.heldCount == 0 && executor.stopReason == nil)
    #expect(sink.events.map(\.kind) == [.keyDown,.keyUp])
    #expect(fake.sent.filter { ($0["item"] as? Object)?["call_id"] as? String == "halt" }.count == 1)
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == 1)
    try await loop.submit("Another question")
    fake.stream.yield(Data(#"{"type":"response.output_text.done","text":"Ready"}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    fake.close()
    _ = try? await run.value
    #expect(answers == ["Stopped by request","Ready"])
    #expect(!loop.paused && fake.captures == 2)
}

@MainActor @Test(arguments:["missing","stale","between","stream"])
func takeoverFrameMustPostdateRelease(sample: String) async throws {
    let fake = Playback(), executor = TandemInput.Executor(testSink:ClickSink())
    let loop = Loop(executor:executor,log:fake)
    let brain = LiveBrain(transport:fake,log:fake,settle:{
        try await loop.refreshAfterTakeover()
        return true
    },capture:fake.shot,execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    loop.onPause = { _ in }
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    defer { loop.stop() }
    try await loop.submit("Work")
    var image: CVPixelBuffer?
    let rc = CVPixelBufferCreate(nil,1024,640,kCVPixelFormatType_32BGRA,nil,&image)
    try #require(rc == 0)
    let buffer = try #require(image)
    executor.observe(.init(kind:.keyDown,keyCode:7,time:1))
    #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
    let stale = mach_absolute_time()
    executor.observe(.init(kind:.keyUp,keyCode:7,time:2))
    let fresh = try #require(executor.lastInputTime) + 1
    if sample == "stream" {
        loop.capture.receive(buffer,time:fresh)
        loop.capture.receive(buffer,time:nil)
    }
    var snapshots = 0
    loop.capture.snapshot = {
        snapshots += 1
        return (buffer, sample == "missing" ? nil : (sample == "between" ? fresh : stale))
    }
    try #require(loop.resume(control:.quiet))
    let valid = sample == "between" || sample == "stream"
    do { try await loop.reassess(); #expect(valid) }
    catch { #expect(!valid); #expect(error as? SessionIssue == .staleTimestamp) }
    #expect(fake.captures == (valid ? 2 : 1))
    #expect(snapshots == (sample == "stream" ? 0 : 1))
}

@MainActor @Test func takeoverBeforeResponseIDArrives() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                          execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    var answers = [String]()
    brain.onAnswer = { answers.append($0) }
    try await brain.submit("Work")
    try brain.pause()
    brain.resume()
    try await brain.reassess()
    let run = Task { try await brain.run {} }
    defer { fake.close(); run.cancel() }
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    emit(#"{"type":"response.created","response":{"id":"delayed"}}"#)
    emit(#"{"type":"response.output_text.done","text":"stale"}"#)
    emit(#"{"type":"response.completed","response":{"id":"delayed"}}"#)
    for _ in 0..<5000 where !fake.rows.contains(where:{ $0["type"] as? String == "response_retired" }) {
        await Task.yield()
    }
    try #require(fake.rows.contains { $0["type"] as? String == "response_retired" })
    #expect(!fake.sent.contains { $0["type"] as? String == "response.cancel" })
    emit(#"{"type":"response.created","response":{"id":"fresh"}}"#)
    emit(#"{"type":"response.output_text.done","text":"new"}"#)
    emit(#"{"type":"response.completed","response":{"id":"fresh"}}"#)
    fake.close()
    _ = try? await run.value
    #expect(answers == ["new"])
}

@MainActor @Test func stopWinsInsideCancelledResponse() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                          execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    var answers = [String]()
    brain.onAnswer = { answers.append($0) }
    let run = Task { try await brain.run {} }
    defer { fake.close(); run.cancel() }
    try await brain.submit("Old work")
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    emit(#"{"type":"response.created","response":{"id":"old"}}"#)
    emit(#"{"type":"response.output_text.done","text":"draft"}"#)
    for _ in 0..<5000 where !fake.rows.contains(where:{ $0["type"] as? String == "response.output_text.done" }) {
        await Task.yield()
    }
    try brain.pause()
    try #require(fake.rows.contains { $0["type"] as? String == "response_retired" })
    for _ in 0..<2 {
        emit(#"{"type":"response.output_item.done","response_id":"old","item":{"type":"function_call","name":"stop","call_id":"halt","arguments":"{}"}}"#)
    }
    emit(#"{"type":"response.completed","response":{"id":"old"}}"#)
    for _ in 0..<5000 where !fake.sent.contains(where:{ ($0["item"] as? Object)?["call_id"] as? String == "halt" }) {
        await Task.yield()
    }
    #expect(answers == ["Stopped by request"])
    #expect(fake.sent.filter { ($0["item"] as? Object)?["call_id"] as? String == "halt" }.count == 1)
    brain.resume()
    try await brain.reassess()
    #expect(fake.captures == 1 && brain.currentRequest.isEmpty)
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == 1)
}

@MainActor @Test func stopDuringPauseRequiresFreshNextSubmit() async throws {
    let fake = Playback(), executor = TandemInput.Executor(testSink:ClickSink())
    let loop = Loop(executor:executor,log:fake)
    let brain = LiveBrain(transport:fake,log:fake,settle:{
        try await loop.refreshAfterTakeover()
        return true
    },capture:fake.shot,execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    loop.onPause = { _ in }
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    defer { loop.stop() }
    try await loop.submit("Work")
    var image: CVPixelBuffer?
    let rc = CVPixelBufferCreate(nil,1024,640,kCVPixelFormatType_32BGRA,nil,&image)
    try #require(rc == 0)
    let buffer = try #require(image)
    executor.observe(.init(kind:.keyDown,keyCode:7,time:1))
    #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
    let stale = mach_absolute_time()
    executor.observe(.init(kind:.keyUp,keyCode:7,time:2))
    let run = Task { try await brain.run {} }
    defer { fake.close(); run.cancel() }
    fake.stream.yield(Data(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"stop","arguments":"{}","call_id":"stopPaused"}}"#.utf8))
    for _ in 0..<5000 where loop.paused { await Task.yield() }
    try #require(!loop.paused && !brain.paused)
    var refreshes = 0
    loop.capture.snapshot = { refreshes += 1; return (buffer,stale) }
    do { try await loop.submit("Next"); Issue.record("Used a pre-release screenshot") }
    catch { #expect(String(describing:error).contains("stale screen timestamp")) }
    #expect(refreshes == 1 && fake.captures == 1)
    loop.capture.snapshot = { (buffer,mach_absolute_time()) }
    try await loop.submit("Next")
    #expect(fake.captures == 2 && executor.heldCount == 0)
}

@Test func staticScreenshotWithoutDisplayAttachment() throws {
    var pixels: CVPixelBuffer?
    let rc = CVPixelBufferCreate(nil,16,16,kCVPixelFormatType_32BGRA,nil,&pixels)
    try #require(rc == 0)
    let image = try #require(pixels)
    var format: CMVideoFormatDescription?
    let result = CMVideoFormatDescriptionCreateForImageBuffer(allocator:nil,imageBuffer:image,formatDescriptionOut:&format)
    try #require(result == 0)
    let description = try #require(format)
    let now = mach_absolute_time()
    var timing = CMSampleTimingInfo(duration:.invalid,
        presentationTimeStamp:CMClockMakeHostTimeFromSystemUnits(now),decodeTimeStamp:.invalid)
    var sample: CMSampleBuffer?
    let code = CMSampleBufferCreateReadyWithImageBuffer(allocator:nil,imageBuffer:image,formatDescription:description,
        sampleTiming:&timing,sampleBufferOut:&sample)
    try #require(code == 0)
    let frame = try #require(sample)
    let time = try #require(SnapshotClock.time(frame))
    #expect(Capture.newer(time,than:now - 1_000))
    #expect(!Capture.newer(time,than:now + 1_000))
    CMSampleBufferSetOutputPresentationTimeStamp(frame,newValue:.zero)
    #expect(SnapshotClock.time(frame) == time)
}

@MainActor @Test func lateStopCannotEndNewWork() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in BatchResult([])},confirm:{_ in false})
    var answers = [String]()
    brain.onAnswer = { answers.append($0) }
    let run = Task { try await brain.run {} }
    defer { fake.close(); run.cancel() }
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    try await brain.submit("First")
    emit(#"{"type":"response.created","response":{"id":"older"}}"#)
    emit(#"{"type":"response.output_text.done","text":"Done"}"#)
    emit(#"{"type":"response.completed","response":{"id":"older"}}"#)
    for _ in 0..<5000 where answers.isEmpty { await Task.yield() }
    try #require(answers == ["Done"])
    try await brain.submit("Second")
    emit(#"{"type":"response.created","response":{"id":"newer"}}"#)
    emit(#"{"type":"response.event","event":{"type":"response.output_item.done","response_id":"older","item":{"type":"function_call","name":"stop","call_id":"late","arguments":"{}"}}}"#)
    emit(#"{"type":"response.event","response_id":"older","event":{"type":"response.output_item.done","item":{"type":"function_call","name":"stop","call_id":"late_outer","arguments":"{}"}}}"#)
    emit(#"{"type":"response.output_text.done","text":"New reply"}"#)
    emit(#"{"type":"response.completed","response":{"id":"newer"}}"#)
    fake.close()
    _ = try? await run.value
    #expect(answers == ["Done","New reply"])
    #expect(brain.currentRequest == "Second")
}

@MainActor @Test(arguments:[false,true]) func interruptedTypingReceipt(byVoice: Bool) async throws {
    let fake = Playback(), sink = ClickSink()
    let executor = TandemInput.Executor(testSink:sink,waitForInterruption:true)
    let loop = Loop(executor:executor,log:fake)
    let display = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let map = Mapping(shotW:100,shotH:100,display:display)
    let bridge = ToolBridge(executor:executor,layout:{[display]},front:{1},sendLike:{_ in false})
    bridge.record(id:"f_1",mapping:map)
    loop.onPause = { _ in }
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ act,_ in
        await bridge.run(act)
    },confirm:{_ in false})
    loop.enableTakeover(brain,bridge:bridge)
    let run = Task { try await brain.run {} }
    defer { loop.stop(); fake.close(); run.cancel() }
    try await loop.submit("Type a long list")
    sink.onFirstPost = {
        if byVoice {
            fake.stream.yield(Data(#"{"type":"input_audio_buffer.speech_started","item_id":"next"}"#.utf8))
            fake.stream.yield(Data(#"{"type":"session.input_transcript.delta","delta":"please wait"}"#.utf8))
        } else {
            Task { @MainActor in
                executor.observe(.init(kind:.mouseMove,time:2))
                try? loop.checkInput()
            }
        }
    }
    fake.stream.yield(try playbackAction("typing",frame:"f_1"))
    for _ in 0..<5000 where !fake.rows.contains(where:{$0["type"] as? String == "interrupted_call"}) {
        await Task.yield()
    }
    let count = sink.events.filter { $0.kind == .keyDown }.count
    #expect(count > 0 && count < 9)
    #expect(executor.heldCount == 0)
    let item = try #require(fake.sent.compactMap{$0["item"] as? Object}.first{$0["call_id"] as? String == "typing"})
    let label = try #require((item["output"] as? [Object])?.first?["text"] as? String)
    let result = try #require(JSONSerialization.jsonObject(with:Data(label.utf8)) as? Object)
    #expect(result["posted_characters"] as? Int == count)
    #expect(result["screen_checked"] as? Bool == false)
    if !byVoice { _ = loop.resume(control:.quiet); try await loop.reassess() }
    for _ in 0..<5000 where fake.captures < 2 { await Task.yield() }
    #expect(fake.captures == 2)
    let frame = try #require(fake.rows.compactMap { $0["takeover"] as? Object }.last)
    if byVoice {
        let state = try #require(frame["state"] as? String)
        #expect(state.contains("spoke") && state.contains("interrupted") && !state.contains("edits"))
        #expect(frame["posted_characters"] as? Int == count)
    } else { #expect((frame["state"] as? String)?.contains("edits") == true) }
}

@Test func invalidSnapshotTimesAreRejected() throws {
    var pixels: CVPixelBuffer?
    try #require(CVPixelBufferCreate(nil,16,16,kCVPixelFormatType_32BGRA,nil,&pixels) == 0)
    let image = try #require(pixels)
    var format: CMVideoFormatDescription?
    try #require(CMVideoFormatDescriptionCreateForImageBuffer(allocator:nil,imageBuffer:image,formatDescriptionOut:&format) == 0)
    for value in [CMTime.zero, .invalid, CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()),CMTime(seconds:60,preferredTimescale:1))] {
        var timing = CMSampleTimingInfo(duration:.invalid,presentationTimeStamp:value,decodeTimeStamp:.invalid)
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(allocator:nil,imageBuffer:image,formatDescription:try #require(format),sampleTiming:&timing,sampleBufferOut:&sample)
        try #require(status == 0)
        let frame = try #require(sample)
        #expect(SnapshotClock.time(frame) == nil)
    }
}

@MainActor @Test func postedCharacterCountOnSuccess() async throws {
    let sink = ClickSink()
    let executor = TandemInput.Executor(testSink:sink)
    let d = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:executor,layout:{[d]},front:{1},sendLike:{_ in false})
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:d))
    let text = String(repeating:"𝛂🇺🇸e\u{301}\n",count:10)
    let result = await bridge.run(Act(frameID:"f",commands:[.type(text)]))
    let json = try #require(JSONSerialization.jsonObject(with:JSONEncoder().encode(result)) as? Object)
    #expect(json["posted_characters"] as? Int == text.count)
    #expect(sink.events.filter{$0.kind == .keyDown}.compactMap(\.text).joined() == text)
}

@MainActor @Test func firstFrameUsesReadyBufferWithoutExtraSettle() async throws {
    let fake = Playback()
    var settles = 0
    let brain = LiveBrain(transport:fake,log:fake,settle:{settles += 1;return true},capture:fake.shot,
                          execute:{_,_ in BatchResult([])},confirm:{_ in false})
    brain.initialFrameReady = true
    fake.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    fake.close()
    _ = try? await brain.run {
        #expect(settles == 0 && fake.captures == 1)
        try await brain.submit("Inspect")
        #expect(settles == 1 && fake.captures == 2)
    }
}

@MainActor @Test func stopFromDelayedCreateCannotCancelFollowUp() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                          execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    var answers = [String]()
    brain.onAnswer = { answers.append($0) }
    try await brain.submit("First")
    try brain.pause()
    brain.resume()
    try await brain.submit("Follow-up")
    for line in [
        #"{"type":"response.created","response":{"id":"first"}}"#,
        #"{"type":"response.output_item.done","response_id":"first","item":{"type":"function_call","name":"stop","call_id":"late","arguments":"{}"}}"#,
        #"{"type":"response.completed","response":{"id":"first"}}"#,
        #"{"type":"response.created","response":{"id":"second"}}"#,
        #"{"type":"response.output_text.done","text":"Second answer"}"#,
        #"{"type":"response.completed","response":{"id":"second"}}"#
    ] { fake.stream.yield(Data(line.utf8)) }
    fake.close()
    _ = try? await brain.run {}
    #expect(answers == ["Second answer"])
    #expect(brain.currentRequest == "Follow-up")
}

@MainActor @Test(arguments:["duplicate","noStart","queued","afterAct","mixedID","period","space"]) func speechDuringToolIgnoresIDsAndPreservesText(delivery: String) async throws {
    let fake = Playback(), sink = ClickSink()
    let executor = TandemInput.Executor(testSink:sink)
    let loop = Loop(executor:executor,log:fake)
    let map = Mapping(shotW:100,shotH:100,display:DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1))
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
        try await executor.execute(.type("old batch"),mapping:map,ticket:0)
        return BatchResult([.ok])
    },confirm:{ _ in false })
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    let run = Task { try await brain.run {} }
    defer { loop.stop(); fake.close(); run.cancel() }
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    let hasStart = delivery == "duplicate"
    if hasStart { emit(#"{"type":"input_audio_buffer.speech_started","event_id":"one"}"#) }
    emit(#"{"type":"session.input_transcript.delta","item_id":"one","delta":"Type old batch in the"}"#)
    if ["afterAct","period","space"].contains(delivery) {
        emit(#"{"type":"session.delegation.created","delegation":{"response_id":"original"}}"#)
    }
    let tail = delivery == "period" ? "." : delivery == "space" ? " " : " document"
    emit(#"{"type":"response.created","response":{"id":"original"}}"#)
    func fragment() {
        if hasStart { emit(#"{"type":"input_audio_buffer.speech_started","event_id":"one"}"#) }
        if delivery == "mixedID" {
            emit(#"{"type":"session.input_transcript.delta","item_id":"other","delta":" document"}"#)
        } else { emit(#"{"type":"session.input_transcript.delta","delta":"\#(tail)"}"#) }
    }
    if !["queued","afterAct"].contains(delivery) { sink.onFirstPost = fragment }
    fake.stream.yield(try playbackAction("typing",frame:"f_1"))
    if delivery == "queued" { fragment() }
    if delivery == "afterAct" {
        for _ in 0..<5000 where !fake.sent.contains(where:{ $0["type"] as? String == "response.create" }) {
            await Task.yield()
        }
        fragment()
    }
    for _ in 0..<5000 where !fake.rows.contains(where:{ $0["delta"] as? String == tail }) {
        await Task.yield()
    }
    let interrupted = !["afterAct","period","space"].contains(delivery)
    #expect(executor.heldCount == 0)
    if interrupted { #expect(executor.postedCharacters < 9) }
    else { #expect(executor.postedCharacters == 9) }
    #expect(brain.currentRequest == "Type old batch in the" + tail)
    // After an edit, the text stays posted but the outstanding follow-up loses authority.
    let retired = interrupted || delivery == "afterAct"
    #expect(fake.rows.filter { $0["type"] as? String == "response_retired" }.count == (retired ? 1 : 0))
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == (interrupted ? 0 : 1))
}

@MainActor @Test func refreshWithoutSourceHasNoFreshFrame() async {
    let capture = Capture()
    await #expect(throws:SessionIssue.noFreshFrame) {
        try await capture.refresh(after:mach_absolute_time())
    }
}

@MainActor @Test(arguments:["tail","follow","fallback","queued","stop","reversed","earlyDelegate"])
func speechRechecksInterruptedWork(path: String) async throws {
    let fake = Playback()
    var attempts = 0, yields = 0, thinking = 0
    var replies = [String]()
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    func interrupt() {
        if !["fallback","queued","earlyDelegate"].contains(path) { emit(#"{"type":"input_audio_buffer.speech_started","item_id":"b"}"#) }
        if ["reversed","earlyDelegate"].contains(path) { emit(#"{"type":"session.delegation.created","delegation":{"response_id":"fresh"}}"#) }
        let fragment = path == "tail" ? " document" : "use bold"
        emit(#"{"type":"session.input_transcript.delta","delta":"\#(fragment)"}"#)
        if path == "stop" {
            emit(#"{"type":"response.output_item.done","response_id":"r","item":{"type":"function_call","name":"stop","call_id":"halt","arguments":"{}"}}"#)
        }
    }
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
        attempts += 1
        if path != "queued" { interrupt() }
        for _ in 0..<5000 where !Task.isCancelled { await Task.yield() }
        return BatchResult([.ok])
    },confirm:{ _ in false })
    // The next delegation arrives before the two-second speech recovery deadline.
    brain.clock = ManualClock()
    brain.onSpeechInterruption = { yields += 1; return true }
    brain.onSpeech = { if yields > 0 { thinking += 1 } }
    brain.onAnswer = { replies.append($0) }
    let prefix = "Type old batch in the"
    let action = try playbackAction("old",frame:"f_1")
    func delegate() {
        emit(#"{"type":"session.input_transcript.delta","item_id":"a","delta":"\#(prefix)"}"#)
        emit(#"{"type":"session.delegation.created","delegation":{"response_id":"r"}}"#)
        emit(#"{"type":"response.created","response":{"id":"r"}}"#)
        fake.stream.yield(action)
    }
    let run = Task { try await brain.run {
        if path == "queued" {
            delegate()
            interrupt()
            // Hold the serial consumer until the reader has seen the action and speech.
            for _ in 0..<5000 where yields == 0 { await Task.yield() }
        }
    } }
    defer { brain.close(); run.cancel() }
    emit(#"{"type":"session.started"}"#)
    if path != "queued" { delegate() }
    // The follow-up frame can precede the stop call on the reader.
    for _ in 0..<5000 where path == "stop" ? replies.isEmpty : fake.captures < 2 {
        await Task.yield()
    }
    #expect(yields == 1)
    #expect(attempts == (path == "queued" ? 0 : 1))
    let creates = fake.sent.filter { $0["type"] as? String == "response.create" }
    if path == "stop" {
        #expect(creates.isEmpty && brain.currentRequest.isEmpty)
        #expect(replies == ["Stopped by request"])
        return
    }
    #expect(brain.currentRequest == prefix + (path == "tail" ? " document" : " use bold"))
    #expect(creates.isEmpty && fake.captures == 2)
    #expect(thinking >= 1)
    let context = try #require(fake.rows.compactMap { $0["takeover"] as? Object }.last)
    #expect(context["previous_request"] as? String == prefix)
    #expect(context["current_request"] as? String == brain.currentRequest)
    #expect(fake.sent.filter { ($0["item"] as? Object)?["call_id"] as? String == "old" }.count == 1)
    if !["reversed","earlyDelegate"].contains(path) { emit(#"{"type":"session.delegation.created","delegation":{"response_id":"fresh"}}"#) }
    emit(#"{"type":"response.created","response":{"id":"fresh"}}"#)
    emit(#"{"type":"response.output_text.done","text":"New answer"}"#)
    emit(#"{"type":"response.completed","response":{"id":"fresh"}}"#)
    for _ in 0..<5000 where replies.isEmpty { await Task.yield() }
    #expect(replies == ["New answer"])
    #expect(!fake.sent.contains { $0["type"] as? String == "response.cancel" })
    #expect(!fake.sent.contains { $0["type"] as? String == "response.create" })
}

@MainActor @Test func unknownAndCandidateEventsLogOnlyNames() async {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    for line in [#"{"type":"session.future_signal","payload":"private"}"#,
                 #"{"type":"response.event","event":{"type":"new.signal","delta":"private"}}"#,
                 #"{"type":"input_audio_buffer.speech_started","item_id":"private"}"#] {
        fake.stream.yield(Data(line.utf8))
    }
    fake.close()
    _ = try? await brain.run {}
    #expect(fake.rows.compactMap { $0["type"] as? String } == ["session.future_signal","new.signal","input_audio_buffer.speech_started"])
    #expect(fake.rows.allSatisfy { $0.count == 1 })
}

@MainActor @Test func manualPauseSupersedesUnconsumedSpeechNote() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    try await brain.submit("work")
    try brain.pause(reason:"speech")
    brain.resume()
    try brain.pause()
    brain.resume()
    try await brain.reassess()
    let note = try #require(fake.rows.compactMap { $0["takeover"] as? Object }.last)
    #expect((note["state"] as? String)?.contains("user edits") == true)
    #expect(note["posted_characters"] == nil)
}

@MainActor @Test func emptyCompletionSeparatesSpokenRequests() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    emit(#"{"type":"session.started"}"#)
    emit(#"{"type":"session.input_transcript.delta","delta":"prior"}"#)
    for i in 1...48 {
        emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"look","call_id":"\#(i)","arguments":"{}"}}"#)
        emit(#"{"type":"response.completed"}"#)
    }
    emit(#"{"type":"session.delegation.created"}"#)
    emit(#"{"type":"response.completed"}"#)
    emit(#"{"type":"session.input_transcript.delta","delta":"new question"}"#)
    emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"look","call_id":"new","arguments":"{}"}}"#)
    fake.close()
    do { _ = try await brain.run {} } catch { #expect(String(describing:error) == "Session closed") }
    #expect(brain.currentRequest == "new question")
    #expect(fake.captures == 51)
}

@MainActor @Test func captureStartupErrorsRetainTheirCategory() async {
    await #expect(throws:SessionIssue.captureStart) {
        try await Capture.starting { throw NSError(domain:"SCStreamErrorDomain",code:-3801) }
    }
    await #expect(throws:CancellationError.self) {
        try await Capture.starting { throw CancellationError() }
    }
}

@MainActor @Test func blankDeltaDoesNotSuppressLaterWordsWithSameID() async throws {
    let fake = Playback()
    var attempts = 0, yields = 0
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
        attempts += 1
        let part = attempts == 1 ? " " : "tail"
        fake.stream.yield(Data(#"{"type":"session.input_transcript.delta","item_id":"old","delta":"\#(part)"}"#.utf8))
        fake.stream.yield(Data(#"{"type":"test.received"}"#.utf8))
        for _ in 0..<5000 where fake.rows.filter({ $0["type"] as? String == "test.received" }).count < attempts {
            await Task.yield()
        }
        return BatchResult([.ok])
    },confirm:{ _ in false })
    brain.onSpeechInterruption = { yields += 1; return true }
    let run = Task { try await brain.run {} }
    defer { brain.close(); run.cancel() }
    try await brain.submit("keep typing")
    for i in 1...2 {
        fake.stream.yield(try playbackAction("t\(i)",frame:"f_\(i)"))
        for _ in 0..<5000 where fake.rows.filter({ $0["type"] as? String == "result" }).count < i && yields == 0 {
            await Task.yield()
        }
    }
    for _ in 0..<5000 where brain.currentRequest != "keep typing tail" { await Task.yield() }
    #expect(attempts == 2 && yields == 1)
    #expect(brain.currentRequest == "keep typing tail")
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == 2)
}

@Test func audioStartupFailuresAreTyped() {
    #expect(throws:SessionIssue.speakerStart) {
        try WaveDevice.startSpeaker { throw NSError(domain:"engine",code:1) }
    }
    #expect(throws:SessionIssue.audioStart) { try Session.requireAudioTrack(false) }
}

@MainActor @Test func delegationBeforeTranscriptUpdatesTypedTask() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                          execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    try await brain.submit("Original task")
    for line in [
        #"{"type":"response.created","response":{"id":"old"}}"#,
        #"{"type":"response.output_text.done","text":"Ready"}"#,
        #"{"type":"response.completed","response":{"id":"old"}}"#,
        #"{"type":"session.delegation.created","delegation":{"response_id":"next"}}"#,
        #"{"type":"session.input_transcript.delta","delta":"Use bold"}"#
    ] { fake.stream.yield(Data(line.utf8)) }
    brain.onAnswer = { _ in }
    fake.close()
    _ = try? await brain.run {}
    #expect(brain.currentRequest == "Use bold")
    #expect(fake.captures == 2)
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == 1)
}

@MainActor @Test(arguments:["typed","recheck","queued","muted"])
func spokenFollowUpDuringLocalTask(path: String) async throws {
    let fake = Playback(), sink = ClickSink()
    let executor = TandemInput.Executor(testSink:sink)
    let loop = Loop(executor:executor,log:fake)
    let recheck = path == "recheck", muted = path == "muted"
    var completed = [String]()
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    let old = try playbackAction("old",frame:recheck ? "f_2" : "f_1")
    func followUp() {
        emit(#"{"type":"session.input_transcript.delta","delta":"use bold"}"#)
        emit(#"{"type":"test.followup_read"}"#)
    }
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ act,_ in
        if completed.isEmpty && fake.captures == (recheck ? 2 : 1) {
            if path != "queued" { followUp() }
            for _ in 0..<5000 where !fake.rows.contains(where:{ $0["type"] as? String == "test.followup_read" }) {
                await Task.yield()
            }
            try Task.checkCancellation()
        }
        completed.append(act.frame_id)
        return BatchResult([.ok])
    },confirm:{ _ in false })
    // The next delegation arrives before the two-second speech recovery deadline.
    brain.clock = ManualClock()
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    loop.onPause = { _ in }
    try await loop.submit("Write a list")
    if muted { loop.setMicrophoneMuted(true) }
    if recheck {
        executor.observe(.init(kind:.mouseMove,time:1))
        #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
        try #require(loop.resume(control:.quiet))
        try await loop.reassess()
        emit(#"{"type":"response.created","response":{"id":"cancelled"}}"#)
    }
    emit(#"{"type":"response.created","response":{"id":"old"}}"#)
    fake.stream.yield(old)
    if path == "queued" { followUp() }
    let run = Task { try await brain.run {} }
    defer { loop.stop(); fake.close(); run.cancel() }
    let fresh = recheck ? "f_3" : "f_2"
    for _ in 0..<5000 where fake.captures < (recheck ? 3 : 2) { await Task.yield() }
    let count = fake.rows.filter { $0["type"] as? String == "speech_interruption" }.count
    #expect(count == (muted ? 0 : 1))
    if muted {
        #expect(completed == ["f_1"] && loop.microphoneMuted)
        #expect(brain.currentRequest == "Write a list")
        return
    }
    #expect(completed.isEmpty && executor.heldCount == 0)
    #expect(brain.currentRequest == "Write a list use bold")
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == (recheck ? 2 : 1))
    #expect(fake.rows.filter { $0["type"] as? String == "interrupted_call" && $0["call_id"] as? String == "old" }.count == 1)
    emit(#"{"type":"session.delegation.created","delegation":{"response_id":"follow"}}"#)
    emit(#"{"type":"response.created","response":{"id":"follow"}}"#)
    fake.stream.yield(try playbackAction("new",frame:fresh))
    for _ in 0..<5000 where !fake.rows.contains(where:{ $0["call_id"] as? String == "new" }) {
        await Task.yield()
    }
    #expect(completed == [fresh])
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == (recheck ? 3 : 2))
}

// Drives LiveBrain with the service's event order. The clock moves only when
// a test advances it, so a held action ends only through cancellation.
@MainActor private final class Rig {
    let fake = Playback(), clock = ManualClock()
    var answers = [String](), executed = [String](), approvals = 0
    var hold = false, held = false, allow = true
    private(set) var brain: LiveBrain!
    private var run: Task<String,Error>?
    private var marks = 0

    init() {
        brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ [unowned self] act,_ in
            executed.append(act.frame_id)
            if hold {
                hold = false
                held = true
                try await clock.sleep(until:clock.now + .seconds(5))
            }
            return BatchResult([.ok])
        },confirm:{ [unowned self] _ in approvals += 1; return allow })
        brain.onResponseRetired = { [unowned self] in cancelled.append($0) }
        brain.clock = clock
        brain.onAnswer = { [unowned self] in answers.append($0) }
        run = Task { [brain] in try await brain!.run {} }
    }
    func finish() async { fake.close(); brain.close(); _ = try? await run?.value }
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    func created(_ id: String) { emit(#"{"type":"response.created","response":{"id":"\#(id)"}}"#) }
    func completed(_ id: String) { emit(#"{"type":"response.completed","response":{"id":"\#(id)"}}"#) }
    func delegated(_ id: String?) {
        emit(id.map { #"{"type":"session.delegation.created","delegation":{"response_id":"\#($0)"}}"# }
             ?? #"{"type":"session.delegation.created"}"#)
    }
    func heard(_ words: String) { emit(#"{"type":"session.input_transcript.delta","delta":"\#(words)"}"#) }
    func reply(_ id: String, _ text: String) {
        emit(#"{"type":"response.output_text.done","text":"\#(text)"}"#)
        completed(id)
    }
    func act(_ id: String, review: Bool = false) throws {
        fake.stream.yield(try playbackAction(id,frame:"f_\(fake.captures)",review:review))
    }
    func until(_ done: () -> Bool) async { for _ in 0..<5000 where !done() { await Task.yield() } }
    // The reader logs an unknown event by name. Then let the consumer catch up.
    func drain() async {
        marks += 1
        let mark = "test.mark\(marks)"
        emit(#"{"type":"\#(mark)"}"#)
        await until { fake.rows.contains { $0["type"] as? String == mark } }
        for _ in 0..<200 { await Task.yield() }
    }
    func takeover() async throws {
        try brain.pause()
        brain.resume()
        try await brain.reassess()
    }
    func startHeldAct(_ id: String = "held") async throws {
        hold = true
        held = false
        try act(id)
        await until { held }
        try #require(held)
    }
    var creates: Int { fake.sent.filter { $0["type"] as? String == "response.create" }.count }
    private(set) var cancelled = [String]()
    var notes: [Object] { fake.rows.compactMap { $0["takeover"] as? Object } }
}

@MainActor @Test(arguments:["ordinary","delegated","delegatedLook","freshDelegated"],["answer","act"])
func typedWorkContinuesAfterTakeover(path: String, outcome: String) async throws {
    let rig = Rig()
    try await rig.brain.submit("Type 1 to 500")
    if path != "ordinary" { rig.delegated("first") }
    rig.created("first")
    if path == "delegatedLook" {
        rig.emit(#"{"type":"response.output_item.done","item":{"call_id":"see","type":"function_call","name":"look","arguments":"{}"}}"#)
        await rig.until { rig.creates == 2 }
        rig.completed("first")
        rig.created("second")
    }
    try await rig.startHeldAct()
    rig.completed(path == "delegatedLook" ? "second" : "first")
    await rig.drain()
    try await rig.takeover()
    if path == "freshDelegated" { rig.delegated("fresh") }
    rig.created("fresh")
    if outcome == "act" { try rig.act("fresh-act"); rig.completed("fresh") }
    else { rig.reply("fresh","after recheck") }
    await rig.drain()
    #expect(!rig.cancelled.contains("fresh"))
    if outcome == "act" { #expect(rig.executed.count == 2 && rig.executed.last == "f_\(rig.fake.captures - 1)") }
    else { #expect(rig.answers == ["after recheck"]) }
    await rig.finish()
}

// The delegation can trail its response or repeat. Neither may use up the
// create that follows a tool result.
@MainActor @Test(arguments:["late","repeated"]) func delegationClaimsOneCreate(order: String) async throws {
    let rig = Rig()
    try await rig.brain.submit("Work")
    if order == "repeated" { rig.delegated("first") }
    rig.created("first")
    if order == "late" { rig.delegated("first") }
    try rig.act("one")
    await rig.until { rig.creates == 2 }
    rig.delegated("first")
    await rig.drain()
    // Still pending at the pause, so its response belongs to the old epoch.
    try await rig.takeover()
    rig.created("stale")
    try rig.act("stale-act")
    rig.completed("stale")
    rig.created("fresh")
    rig.reply("fresh","Done")
    await rig.drain()
    #expect(rig.cancelled.contains("stale") && !rig.cancelled.contains("fresh"))
    #expect(rig.executed.count == 1 && rig.answers == ["Done"])
    await rig.finish()
}

@MainActor @Test func spokenDelegationWithoutCreateRunsAndResumes() async throws {
    let rig = Rig()
    rig.emit(#"{"type":"session.started"}"#)
    rig.heard("Type a list")
    rig.delegated("spoken")
    rig.created("spoken")
    await rig.until { rig.fake.captures == 1 }
    await rig.drain()
    try await rig.startHeldAct()
    #expect(rig.creates == 0 && rig.cancelled.isEmpty)
    rig.completed("spoken")
    await rig.drain()
    try await rig.takeover()
    rig.created("fresh")
    rig.reply("fresh","Done")
    await rig.drain()
    #expect(rig.cancelled.isEmpty && rig.answers == ["Done"])
    await rig.finish()
}

@MainActor @Test(arguments:["spokenFirst","typedFirst","unnamed"])
func newSpeechDisplacesPendingTypedCreate(order: String) async throws {
    let rig = Rig()
    try await rig.brain.submit("Type a list")
    if order == "typedFirst" { rig.delegated("typed") }
    rig.heard("Open Safari instead")
    await rig.until { rig.brain.currentRequest == "Open Safari instead" }
    rig.delegated(order == "unnamed" ? nil : "spoken")
    let known = try playbackAction("typed-act",frame:"f_\(rig.fake.captures)")
    func typed() async throws {
        rig.created("typed")
        rig.fake.stream.yield(known)
        rig.completed("typed")
        await rig.drain()
    }
    if order == "typedFirst" { try await typed() }
    rig.created("spoken")
    try rig.act("spoken-act")
    rig.completed("spoken")
    await rig.until { !rig.executed.isEmpty }
    await rig.drain()
    if order != "typedFirst" { try await typed() }
    #expect(rig.cancelled == ["typed"])
    #expect(rig.executed.count == 1)
    #expect(rig.fake.rows.contains { $0["type"] as? String == "interrupted_call" && $0["call_id"] as? String == "typed-act" })
    await rig.finish()
}

// Words heard after a typed create can make its own delegation look spoken.
// The request changed, so the leftover entry stays and costs one recheck
// answer. The silence retry must still finish the work.
@MainActor @Test func misreadDelegationRecoversOnRetry() async throws {
    let rig = Rig()
    try await rig.brain.submit("Type a list")
    rig.heard("and hurry")
    rig.delegated("typed")
    rig.created("typed")
    await rig.drain()
    try await rig.startHeldAct()
    try await rig.takeover()
    rig.created("fresh")
    rig.reply("fresh","Lost")
    await rig.drain()
    #expect(rig.cancelled.contains("fresh") && rig.answers.isEmpty)
    rig.clock.advance(.seconds(20))
    await rig.until { rig.notes.count == 2 }
    rig.created("retry")
    try rig.act("retry-act")
    await rig.drain()
    #expect(!rig.cancelled.contains("retry") && rig.executed == ["f_1","f_3"])
    await rig.finish()
}

@MainActor @Test func unnamedDelegationLeavesTypedCreatePending() async throws {
    let rig = Rig()
    try await rig.brain.submit("Work")
    rig.delegated(nil)
    rig.created("typed")
    try await rig.startHeldAct()
    rig.completed("typed")
    await rig.drain()
    try await rig.takeover()
    rig.created("fresh")
    rig.reply("fresh","Done")
    await rig.drain()
    #expect(!rig.cancelled.contains("fresh") && rig.answers == ["Done"])
    await rig.finish()
}

@MainActor @Test(arguments:["beforeDelegation","beforeCreated","running"])
func oldResponseNeverActsAfterResume(paused: String) async throws {
    let rig = Rig()
    try await rig.brain.submit("Work")
    if paused != "beforeDelegation" { rig.delegated("old") }
    if paused == "running" {
        rig.created("old")
        try await rig.startHeldAct()
    }
    await rig.drain()
    try await rig.takeover()
    if paused == "beforeDelegation" { rig.delegated("old") }
    if paused != "running" { rig.created("old") }
    // Even an old call citing the newest frame is refused.
    try rig.act("late")
    rig.completed("old")
    rig.delegated("fresh")
    rig.created("fresh")
    let current = "f_\(rig.fake.captures)"
    let action = try playbackAction("fresh-act",frame:current)
    rig.fake.stream.yield(action)
    rig.fake.stream.yield(action)
    rig.emit(#"{"type":"response.output_item.done","response_id":"old","item":{"type":"function_call","call_id":"later","name":"act","arguments":"{\"frame_id\":\"\#(current)\",\"commands\":[{\"do\":\"type\",\"text\":\"old\"}]}"}}"#)
    rig.completed("fresh")
    await rig.drain()
    #expect(rig.cancelled == ["old"])
    #expect(rig.executed == (paused == "running" ? ["f_1",current] : [current]))
    await rig.finish()
}

// A spoken delegation waiting behind an older response is also old work.
@MainActor @Test func pauseCancelsWaitingSpokenDelegation() async throws {
    let rig = Rig()
    try await rig.brain.submit("Type a list")
    rig.heard("Open Safari instead")
    await rig.until { rig.brain.currentRequest == "Open Safari instead" }
    rig.delegated("spoken")
    rig.created("typed")
    await rig.drain()
    try await rig.takeover()
    rig.completed("typed")
    rig.created("spoken")
    rig.reply("spoken","Old")
    rig.created("fresh")
    rig.reply("fresh","New")
    await rig.drain()
    #expect(rig.cancelled == ["typed","spoken"] && rig.answers == ["New"])
    await rig.finish()
}

@MainActor @Test func submitDisplacesClaimedCreate() async throws {
    let rig = Rig()
    try await rig.brain.submit("First")
    rig.delegated("first")
    await rig.drain()
    try await rig.brain.submit("Second")
    rig.created("first")
    try rig.act("first-act")
    rig.completed("first")
    rig.delegated("second")
    rig.created("second")
    rig.reply("second","Second done")
    await rig.drain()
    #expect(rig.cancelled == ["first"] && rig.executed.isEmpty)
    #expect(rig.answers == ["Second done"])
    await rig.finish()
}

@MainActor @Test(arguments:["silent","accepted"]) func silenceRetryKeepsTakeoverNote(path: String) async throws {
    let rig = Rig()
    try await rig.brain.submit("Type 1 to 500")
    rig.delegated("first")
    rig.created("first")
    try await rig.startHeldAct()
    rig.completed("first")
    await rig.drain()
    try await rig.takeover()
    #expect(rig.creates == 2 && rig.notes.count == 1)
    if path == "accepted" {
        rig.created("fresh")
        try rig.act("fresh-act")
        await rig.until { rig.creates == 3 }
    }
    await rig.drain()
    let frames = rig.fake.captures, creates = rig.creates
    #expect(rig.clock.waiting(in:.seconds(20)))
    rig.clock.advance(.seconds(20))
    await rig.until { rig.creates > creates }
    #expect(rig.creates == creates + 1)
    if path == "accepted" {
        #expect(rig.fake.captures == frames && rig.notes.count == 1)
    } else {
        // The current frame and the same note arrive before the create.
        #expect(rig.fake.captures == frames + 1 && rig.notes.count == 2)
        #expect(rig.notes.last?["previous_request"] as? String == "Type 1 to 500")
        #expect(rig.notes.last?["state"] as? String == rig.notes.first?["state"] as? String)
        #expect(rig.fake.sent.last?["type"] as? String == "response.create")
        rig.created("retry")
        try rig.act("retry-act")
        await rig.drain()
        #expect(rig.executed.last == "f_\(frames + 1)" && rig.executed.count == 2)
        // The retry's act posted its own create, still open at this pause. Its
        // response is old work. The unanswered create before it must not shift
        // that pairing onto the response to the new recheck.
        #expect(rig.creates == creates + 2)
        try await rig.takeover()
        rig.created("after-act")
        rig.completed("after-act")
        rig.created("next")
        rig.reply("next","Done")
        await rig.drain()
        #expect(rig.cancelled.contains("after-act") && !rig.cancelled.contains("next"))
        #expect(rig.answers == ["Done"])
    }
    await rig.finish()
}

@MainActor @Test func unansweredCreateCannotBlockNextTakeover() async throws {
    let rig = Rig()
    try await rig.brain.submit("Work")
    rig.created("first")
    try rig.act("one")
    await rig.until { rig.creates == 2 }
    rig.completed("first")
    await rig.drain()
    rig.clock.advance(.seconds(20))
    await rig.until { rig.creates == 3 }
    rig.created("retry")
    try await rig.startHeldAct()
    rig.completed("retry")
    await rig.drain()
    try await rig.takeover()
    // One answer was lost, so an entry from before the pause was left over.
    rig.created("fresh")
    rig.reply("fresh","Done")
    await rig.drain()
    #expect(!rig.cancelled.contains("fresh") && rig.answers == ["Done"])
    await rig.finish()
}

@MainActor @Test func retryYieldsToSecondTakeover() async throws {
    let fake = Playback(), clock = ManualClock()
    var brain: LiveBrain!
    var interrupt = false
    brain = LiveBrain(transport:fake,log:fake,settle:{
        if interrupt { interrupt = false; try brain.pause() }
        return true
    },capture:fake.shot,execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    brain.clock = clock
    try await brain.submit("Work")
    try brain.pause()
    brain.resume()
    try await brain.reassess()
    for _ in 0..<5000 where !clock.waiting(in:.seconds(20)) { await Task.yield() }
    interrupt = true
    clock.advance(.seconds(20))
    for _ in 0..<5000 where !brain.paused { await Task.yield() }
    for _ in 0..<200 { await Task.yield() }
    // Yielding during the retry frame neither posts a create nor ends the session.
    #expect(brain.paused && fake.captures == 2)
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == 2)
    brain.resume()
    try await brain.reassess()
    #expect(fake.rows.compactMap { $0["takeover"] as? Object }.count == 2)
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == 3)
    brain.close()
}

@MainActor @Test(arguments:["quiet","newRequest","speech","stop"]) func interruptionNotesSayWhatToDo(path: String) async throws {
    let rig = Rig()
    try await rig.brain.submit("Type a list")
    if path == "stop" {
        rig.emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"stop","call_id":"halt","arguments":"{}"}}"#)
        await rig.until { !rig.answers.isEmpty }
        let item = try #require(rig.fake.sent.compactMap { $0["item"] as? Object }.first { $0["call_id"] as? String == "halt" })
        let text = try #require((item["output"] as? [Object])?.first?["text"] as? String)
        #expect(text.contains("Do not continue") && !text.contains("continuing"))
        try await rig.brain.submit("Next")
        #expect(rig.notes.isEmpty)
        await rig.finish()
        return
    }
    try rig.brain.pause(reason:path == "speech" ? "speech" : "user_input")
    rig.brain.resume()
    if path == "newRequest" { try await rig.brain.submit("Use commas") } else { try await rig.brain.reassess() }
    let note = try #require(rig.notes.last), state = try #require(note["state"] as? String)
    #expect(note["previous_request"] as? String == "Type a list")
    if path == "speech" {
        #expect(state.contains("The user spoke and the action was interrupted. Characters posted: 0"))
        #expect(!state.contains("using the Mac"))
    } else {
        for part in ["by using the Mac","now quiet","new frame","Keep all user edits","still missing","unsafe or unclear","No prior approval"] {
            #expect(state.contains(part))
        }
        #expect(note["current_request"] as? String == (path == "newRequest" ? "Use commas" : nil))
        #expect(state.contains("new request") == (path == "newRequest"))
    }
    await rig.finish()
}

// First case: approved, then interrupted while posting. Second: the answer to
// the approval panel itself arrives after the takeover and recheck.
@MainActor @Test(arguments:["posting","answering"]) func approvalExpiresAtTakeover(path: String) async throws {
    let fake = Playback(), clock = ManualClock()
    let (answer, reply) = AsyncStream<Void>.makeStream()
    var asked = 0, approvedRuns = [String](), held = false
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ act,approved in
        #expect(approved)
        approvedRuns.append(act.frame_id)
        held = true
        try await clock.sleep(until:clock.now + .seconds(5))
        return BatchResult([.ok])
    },confirm:{ _ in
        asked += 1
        if asked > 1 { return false }
        // Ignores cancellation on purpose, like a click already under way.
        if path == "answering" { await Task { for await _ in answer {} }.value }
        return true
    })
    brain.endOnRefusal = true   // As a harness run does, so the second No ends the run.
    let run = Task { try await brain.run {} }
    try await brain.submit("Send it")
    fake.stream.yield(try playbackAction("send",frame:"f_1",review:true))
    for _ in 0..<5000 where path == "posting" ? !held : asked == 0 { await Task.yield() }
    try #require(asked == 1)
    try brain.pause()
    brain.resume()
    try await brain.reassess()
    reply.finish()
    fake.stream.yield(try playbackAction("again",frame:"f_2",review:true))
    let result = try await run.value
    // The repeated action asks again, and the second answer decides.
    #expect(asked == 2 && result == "REFUSED")
    #expect(approvedRuns == (path == "posting" ? ["f_1"] : []))
}

@MainActor @Test(arguments:["button","globalShortcut","escape","voice","refusal"])
func stoppedWorkNeverRestarts(route: String) async throws {
    let fake = Playback(), clock = ManualClock()
    let executor = TandemInput.Executor(testSink:ClickSink())
    let loop = Loop(executor:executor,log:fake)
    loop.onPause = { _ in }
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                          execute:{ _,_ in BatchResult([.ok]) },confirm:{ _ in false })
    brain.endOnRefusal = route == "refusal"   // A harness refusal ends the run. The app's does not.
    brain.clock = clock
    brain.onAnswer = { _ in }
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    let run = Task { try await brain.run {} }
    defer { loop.stop(); fake.close(); run.cancel() }
    try await loop.submit("Work")
    // Take over and recheck first, so both the note and retry timer are live.
    executor.observe(.init(kind:.mouseMove,time:1))
    #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
    try #require(loop.resume(control:.quiet))
    try await loop.reassess()
    for _ in 0..<5000 where !clock.waiting(in:.seconds(20)) { await Task.yield() }
    try #require(clock.waiting(in:.seconds(20)))
    switch route {
    case "button": loop.stop(control:.button)
    case "globalShortcut": loop.stop(control:.globalShortcut)
    case "escape":
        for time in [2.0,2.1] { executor.observe(.init(kind:.keyDown,keyCode:53,time:time)) }
        #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
        #expect(executor.stopReason != nil)
    case "voice":
        fake.stream.yield(Data(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"stop","call_id":"halt","arguments":"{}"}}"#.utf8))
        for _ in 0..<5000 where !brain.currentRequest.isEmpty { await Task.yield() }
        #expect(brain.currentRequest.isEmpty)
    default:
        fake.stream.yield(try playbackAction("send",frame:"f_2",review:true))
        #expect(try await run.value == "REFUSED")
    }
    let sent = fake.sent.count, frames = fake.captures
    _ = loop.resume(control:.quiet)
    try await loop.reassess()
    clock.advance(.seconds(60))
    for _ in 0..<500 { await Task.yield() }
    #expect(fake.sent.count == sent && fake.captures == frames)
    #expect(!fake.rows.contains { $0["type"] as? String == "silence_retry" })
}

@MainActor @Test func pairingLogUsesOpaqueTags() async throws {
    let rig = Rig()
    try await rig.brain.submit("Work")
    rig.delegated("resp_secret")
    rig.created("resp_secret")
    rig.reply("resp_secret","Done")
    rig.delegated("resp_spoken")
    rig.created("resp_spoken")
    rig.delegated(nil)
    await rig.drain()
    let rows = rig.fake.rows.filter { ["session.delegation.created","response.created"].contains($0["type"] as? String ?? "") }
    #expect(rows.compactMap { $0["matched_create"] as? Bool } == [true,true,false,false,false])
    let tags = rows.compactMap { $0["response_tag"] as? String }
    try #require(tags.count == 4)
    #expect(tags[0] == tags[1] && tags[2] == tags[3] && tags[0] != tags[2])
    #expect(tags.allSatisfy { $0.count == 6 && $0.allSatisfy(\.isHexDigit) })
    #expect(!String(describing:rig.fake.rows).contains("resp_"))
    await rig.finish()
}

@MainActor @Test func auditTakeoverDuringActAfterSuccessfulRetry() async throws {
    let rig = Rig()
    try await rig.brain.submit("Type a list")
    rig.created("first")
    try rig.act("one")
    await rig.until { rig.creates == 2 }
    rig.completed("first")
    await rig.drain()
    rig.clock.advance(.seconds(20))
    await rig.until { rig.creates == 3 }
    rig.created("retry")
    try rig.act("two")
    await rig.until { rig.creates == 4 }
    rig.completed("retry")
    rig.created("after-act")
    try await rig.startHeldAct()
    rig.completed("after-act")
    await rig.drain()
    try await rig.takeover()
    rig.created("fresh")
    rig.reply("fresh","Done")
    await rig.drain()
    #expect(!rig.cancelled.contains("fresh") && rig.answers == ["Done"])
    await rig.finish()
}

// One response makes two calls, so two creates go out. Neither is answered.
@MainActor @Test func twoUnansweredCreatesThenTakeover() async throws {
    let rig = Rig()
    try await rig.brain.submit("Work")
    rig.created("first")
    for count in 2...3 {
        try rig.act("call\(count)")
        await rig.until { rig.creates == count }
    }
    rig.completed("first")
    await rig.drain()
    rig.clock.advance(.seconds(20))
    await rig.until { rig.creates == 4 }
    rig.created("retry")
    try await rig.startHeldAct()
    rig.completed("retry")
    await rig.drain()
    try await rig.takeover()
    rig.created("fresh")
    rig.reply("fresh","Done")
    await rig.drain()
    #expect(!rig.cancelled.contains("fresh") && rig.answers == ["Done"])
    await rig.finish()
}

// A create is lost and retried before each of two takeovers in one task.
@MainActor @Test func unansweredCreateThenRepeatedTakeover() async throws {
    let rig = Rig()
    try await rig.brain.submit("Work")
    var response = "start"
    rig.created(response)
    for round in 1...2 {
        try rig.act("act\(round)")
        await rig.until { rig.fake.rows.contains { $0["type"] as? String == "result" && $0["call_id"] as? String == "act\(round)" } }
        rig.completed(response)
        await rig.drain()
        let creates = rig.creates
        rig.clock.advance(.seconds(20))
        await rig.until { rig.creates > creates }
        rig.created("retry\(round)")
        try await rig.startHeldAct("held\(round)")
        rig.completed("retry\(round)")
        await rig.drain()
        try await rig.takeover()
        response = "fresh\(round)"
        rig.created(response)
    }
    rig.reply(response,"Done")
    await rig.drain()
    #expect(!rig.cancelled.contains { $0.hasPrefix("fresh") } && rig.answers == ["Done"])
    #expect(rig.executed.count == 4)
    await rig.finish()
}

// Every create is answered, but late. Only the newest recheck may speak or act.
@MainActor @Test func lateAnswersAcrossTwoTakeoversAreRetired() async throws {
    let rig = Rig()
    try await rig.brain.submit("Work")
    try await rig.takeover()
    try await rig.takeover()
    for id in ["old1","old2"] {
        rig.created(id)
        try rig.act(id + "-act")
        rig.reply(id,"Stale")
    }
    rig.created("fresh")
    try rig.act("fresh-act")
    rig.completed("fresh")
    await rig.until { !rig.executed.isEmpty }
    rig.created("last")
    rig.reply("last","Done")
    await rig.drain()
    #expect(rig.cancelled == ["old1","old2"] && rig.executed == ["f_3"] && rig.answers == ["Done"])
    await rig.finish()
}

@MainActor @Test(arguments:["stop","answer"]) func auditExpiredPriorRequest(_ kind:String) async throws {
    let rig=Rig()
    try await rig.brain.submit("Old")
    rig.clock.advance(.seconds(4))
    try rig.brain.pause();rig.brain.resume()
    try await rig.brain.submit("New")
    rig.created("old")
    if kind=="stop" {
        rig.emit(#"{"type":"response.output_item.done","response_id":"old","item":{"type":"function_call","name":"stop","call_id":"late","arguments":"{}"}}"#)
        rig.completed("old")
    } else {rig.reply("old","Stale")}
    rig.created("new")
    rig.reply("new","Done")
    await rig.drain()
    #expect(rig.brain.currentRequest=="New")
    #expect(rig.answers==["Done"])
    await rig.finish()
}

// Speech recovery. The service does not delegate words that interrupt a tool,
// so Tandem asks once, two seconds after the last words.
private extension Rig {
    var recoveries: [String] {
        fake.rows.filter { $0["type"] as? String == "speech_recovery" }.map {
            ($0["state"] as? String ?? "") + (($0["reason"] as? String).map { ":" + $0 } ?? "")
        }
    }
    var state: String { notes.last?["state"] as? String ?? "" }
    func interruptWithSpeech(_ words: String, during id: String = "held") async throws {
        brain.onSpeechInterruption = { true }
        try await startHeldAct(id)
        heard(words)
        await drain()
        #expect(fake.rows.contains { $0["type"] as? String == "interrupted_call" && $0["call_id"] as? String == id })
    }
    func startSpeech(_ words: String) async throws {
        try await brain.submit("Type 1 to 500")
        created("old")
        try await interruptWithSpeech(words)
        #expect(creates == 1)
    }
    func quiet() async {
        clock.advance(.seconds(2))
        await drain()
    }
}

// Before the next quiet period, even the latest frame predates the correction.
// The outstanding create can already have a named delegation but no response.
@MainActor @Test(arguments:["pending","claimed","started"],["act","stop","text"])
func correctionOvertakesUnansweredSpeechCreate(stage: String, output: String) async throws {
    let rig = Rig()
    rig.emit(#"{"type":"session.started"}"#)
    await rig.drain()
    try await rig.startSpeech("Open the document.")
    rig.completed("old")
    await rig.drain()
    await rig.quiet()
    #expect(rig.creates == 2)
    let frame = rig.fake.captures
    if stage == "claimed" { rig.delegated("earlier") }
    if stage == "started" { rig.created("earlier") }
    rig.heard(" Wait, leave it closed and tell me its name.")
    await rig.drain()
    if stage != "started" { rig.created("earlier") }
    if output == "text" {
        rig.reply("earlier","Opened")
    } else {
        if output == "act" { rig.fake.stream.yield(try playbackAction("obsolete",frame:"f_\(frame)")) }
        else { rig.halt("obsolete") }
        rig.completed("earlier")
    }
    await rig.drain()
    #expect(rig.executed.count == 1 && rig.answers.isEmpty && rig.brain.speechPending)
    await rig.quiet()
    #expect(rig.creates == 3 && rig.fake.captures > frame)
    #expect(rig.state.contains("Open the document. Wait, leave it closed and tell me its name."))
    rig.created("corrected")
    rig.reply("corrected","Budget")
    await rig.drain()
    #expect(rig.answers == ["Budget"] && rig.executed.count == 1)
    #expect(rig.brain.idle && rig.brain.settled)
    await rig.finish()
}

// The spoken delegation and the local quiet recovery get one answer between
// them. The previous typed request still has a separate late reply.
@MainActor @Test func spokenAnswerDischargesMergedRecovery() async throws {
    let rig = Rig()
    rig.emit(#"{"type":"session.started"}"#)
    await rig.drain()
    try await rig.brain.submit("Open the document")
    try rig.brain.pause(reason:"speech")
    rig.brain.resume()
    rig.heard("Just read the filename instead")
    await rig.drain()
    await rig.quiet()
    #expect(rig.creates == 2)
    rig.delegated("spoken")
    rig.created("spoken")
    rig.reply("spoken","Budget")
    await rig.drain()
    rig.created("old")
    rig.reply("old","Opened")
    await rig.drain()
    rig.clock.advance(.seconds(30))
    await rig.drain()
    #expect(rig.cancelled.contains("old") && rig.answers == ["Budget"])
    #expect(rig.creates == 2 && rig.brain.idle && rig.brain.settled)
    try await rig.brain.submit("What is the extension?")
    rig.created("next")
    rig.reply("next","PDF")
    await rig.drain()
    #expect(rig.answers == ["Budget","PDF"] && rig.executed.isEmpty)
    #expect(rig.brain.idle && rig.brain.settled)
    await rig.finish()
}

@MainActor @Test func spokenChangeIsSentOnceAndActsOnce() async throws {
    let rig = Rig()
    try await rig.startSpeech("Change the goal:")
    rig.heard(" continue only")
    rig.heard(" through 120")
    rig.heard(".")
    await rig.drain()
    rig.clock.advance(.milliseconds(1999))
    await rig.drain()
    #expect(rig.creates == 1)
    rig.clock.advance(.milliseconds(1))
    await rig.drain()
    #expect(rig.creates == 2)
    #expect(rig.state.contains("“Change the goal: continue only through 120.”"))
    for part in ["interrupted","continue unfinished work","Apply corrections","call stop","unclear, ask","new frame","No prior approval","Characters posted: 0"] {
        #expect(rig.state.contains(part))
    }
    #expect(rig.notes.last?["current_request"] as? String == "Change the goal: continue only through 120.")
    #expect(rig.notes.last?["previous_request"] as? String == "Type 1 to 500")
    #expect(rig.fake.sent.last?["type"] as? String == "response.create")
    rig.created("new")
    try rig.act("new-act")
    rig.completed("new")
    await rig.drain()
    #expect(rig.executed == ["f_1","f_3"] && !rig.cancelled.contains("new"))
    #expect(rig.creates == 3) // The third returns the new act's result.
    #expect(rig.recoveries == ["armed","sent"])
    await rig.finish()
}

@MainActor @Test(arguments:["tool","text","nothing"]) func spokenStopEndsWork(outcome: String) async throws {
    let rig = Rig()
    try await rig.startSpeech("Stop")
    await rig.quiet()
    #expect(rig.creates == 2)
    rig.created("new")
    if outcome == "tool" {
        rig.emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"stop","call_id":"halt","arguments":"{}"}}"#)
    }
    if outcome == "text" { rig.reply("new","Okay, stopped.") } else { rig.completed("new") }
    await rig.drain()
    #expect(rig.answers == (outcome == "tool" ? ["Stopped by request"] : outcome == "text" ? ["Okay, stopped."] : []))
    let sent = rig.creates
    rig.clock.advance(.seconds(60))
    await rig.drain()
    #expect(rig.creates == sent && rig.executed.count == 1)
    if outcome == "tool" { #expect(rig.brain.currentRequest.isEmpty) }
    try await rig.brain.submit("Next")
    rig.created("next")
    try rig.act("next-act")
    rig.completed("next")
    await rig.drain()
    #expect(rig.executed.count == 2 && rig.brain.currentRequest == "Next")
    await rig.finish()
}

@MainActor @Test(arguments:["once","duplicate","unnamed"]) func delegationBeforeQuietWins(path: String) async throws {
    let rig = Rig()
    try await rig.startSpeech("Use bold")
    rig.delegated(path == "unnamed" ? nil : "service")
    if path == "duplicate" { rig.delegated("service") }
    rig.created("service")
    if path == "duplicate" { rig.delegated("service"); rig.created("service") }
    await rig.drain()   // The delegation must be read before the clock moves.
    await rig.quiet()
    #expect(rig.creates == 1)
    try rig.act("service-act")
    rig.completed("service")
    await rig.drain()
    #expect(rig.executed == ["f_1","f_2"] && !rig.cancelled.contains("service"))
    #expect(rig.recoveries == ["armed","cancelled:delegation"])
    await rig.finish()
}

// The late delegation can land at any point after the request was sent.
@MainActor @Test(arguments:["beforeAnswer","crossed","afterCreated","afterAct","afterReply"])
func delegationAfterRecoveryIsRetired(path: String) async throws {
    let rig = Rig()
    try await rig.startSpeech("Use bold")
    await rig.quiet()
    func late() async throws {
        if path != "crossed" { rig.delegated("late") }
        rig.created("late")
        try rig.act("late-act")
        rig.reply("late","Late answer")
        await rig.drain()
    }
    if path == "beforeAnswer" {
        // The service answers the delegation first, so that one wins instead.
        rig.delegated("late")
        rig.created("late")
        rig.created("other")
        try rig.act("other-act")
        rig.reply("other","Other answer")
        await rig.drain()
        try rig.act("late-act")
        rig.completed("late")
        await rig.drain()
        #expect(rig.executed == ["f_1","f_3"] && rig.answers.isEmpty)
        #expect(rig.cancelled == ["old","other"])
        await rig.finish()
        return
    }
    if path == "crossed" { rig.delegated("late") }
    rig.created("new")
    if path == "afterCreated" { rig.delegated("late") }
    let answers = path == "afterReply" ? ["Done"] : [String]()
    if path == "afterReply" { rig.reply("new","Done") }
    else { try rig.act("new-act"); rig.completed("new") }
    await rig.drain()
    try await late()
    #expect(rig.executed.count == (path == "afterReply" ? 1 : 2))
    #expect(rig.answers == answers)
    #expect(rig.cancelled == ["old","late"])
    if path != "afterReply" {
        // Retiring it must not disturb the turn that did win.
        rig.created("result")
        rig.reply("result","Done")
        await rig.drain()
        #expect(rig.answers == ["Done"] && rig.cancelled == ["old","late"])
    }
    await rig.finish()
}

// A retired response in the middle must not take the running one's rights.
@MainActor @Test(arguments:[true,false]) func winnerCanStopAfterRetiredResponse(delegated: Bool) async throws {
    let rig = Rig()
    try await rig.startSpeech("Stop")
    await rig.quiet()
    rig.created("new")
    if delegated { rig.delegated("late") }
    rig.created("late")
    rig.emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"stop","call_id":"wrong","arguments":"{}"}}"#)
    rig.completed("late")
    await rig.drain()
    #expect(rig.answers.isEmpty)
    rig.emit(#"{"type":"response.output_item.done","response_id":"new","item":{"type":"function_call","name":"stop","call_id":"halt","arguments":"{}"}}"#)
    await rig.drain()
    #expect(rig.answers == ["Stopped by request"] && rig.brain.currentRequest.isEmpty)
    #expect(rig.executed.count == 1)
    await rig.finish()
}

@MainActor @Test func fragmentsRestartQuietWindow() async throws {
    let rig = Rig()
    try await rig.startSpeech("one")
    for word in ["two","three","four","five"] {
        rig.clock.advance(.seconds(1))
        rig.heard(" " + word)
        await rig.drain()
    }
    #expect(rig.creates == 1)
    await rig.quiet()
    #expect(rig.creates == 2 && rig.state.contains("“one two three four five”"))
    rig.clock.advance(.seconds(3))
    await rig.drain()
    #expect(rig.creates == 2 && rig.recoveries == ["armed","sent"])
    await rig.finish()
}

@MainActor @Test(arguments:["named","unnamed","completedNamed","completedUnnamed"])
func interruptedResponseCannotReplyAfterRecovery(path: String) async throws {
    let rig = Rig()
    try await rig.brain.submit("Type 1 to 500")
    rig.created("old")
    rig.brain.onSpeechInterruption = { true }
    try await rig.startHeldAct()
    if path.hasPrefix("completed") { rig.completed("old") }
    rig.heard("Use bold")
    await rig.drain()
    await rig.quiet()
    #expect(rig.creates == 2)
    let origin = path.lowercased().hasSuffix("unnamed") ? "" : #""response_id":"old","#
    let frame = rig.fake.captures
    func late(_ name: String, _ arguments: String) {
        rig.emit(#"{"type":"response.output_item.done",\#(origin)"item":{"type":"function_call","call_id":"late-\#(name)","name":"\#(name)","arguments":"\#(arguments)"}}"#)
    }
    late("act",#"{\"frame_id\":\"f_\#(frame)\",\"commands\":[{\"do\":\"type\",\"text\":\"old\"}]}"#)
    late("stop","{}")
    rig.emit(#"{"type":"response.output_text.done",\#(origin)"text":"Old answer"}"#)
    rig.completed("old")
    await rig.drain()
    #expect(rig.executed.count == 1 && rig.answers.isEmpty && rig.creates == 2)
    #expect(!rig.brain.currentRequest.isEmpty)
    rig.created("new")
    try rig.act("new-act")
    rig.completed("new")
    await rig.drain()
    #expect(rig.executed == ["f_1","f_\(frame)"])
    await rig.finish()
}

@MainActor @Test(arguments:["inWindow","unanswered"]) func physicalTakeoverCarriesSpokenWords(path: String) async throws {
    let rig = Rig()
    try await rig.startSpeech("Stop")
    rig.heard(" at 120")
    await rig.drain()
    if path == "unanswered" { await rig.quiet() }
    let creates = rig.creates
    try await rig.takeover()
    #expect(rig.creates == creates + 1)
    #expect(rig.state.contains("“Stop at 120”") && rig.state.contains("used the Mac"))
    #expect(rig.state.contains("Keep all user edits") && !rig.state.contains("Continue the request"))
    #expect(rig.notes.last?["current_request"] as? String == "Stop at 120")
    await rig.quiet()
    #expect(rig.creates == creates + 1)
    if path == "unanswered" { rig.created("stale"); rig.completed("stale") }
    rig.created("fresh")
    try rig.act("fresh-act")
    rig.completed("fresh")
    await rig.drain()
    #expect(rig.executed.count == 2 && !rig.cancelled.contains("fresh"))
    #expect(rig.recoveries == (path == "inWindow" ? ["armed","cancelled:user_input"] : ["armed","sent"]))
    await rig.finish()
}

@MainActor @Test func confirmationSuppressesRecovery() async throws {
    let fake = Playback(), clock = ManualClock()
    let (answer, reply) = AsyncStream<Void>.makeStream()
    var asked = 0, executed = 0
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
        executed += 1
        return BatchResult([.ok])
    },confirm:{ _ in
        asked += 1
        if asked > 1 { return false }
        await Task { for await _ in answer {} }.value
        return true
    })
    brain.clock = clock
    brain.onSpeechInterruption = { true }
    let run = Task { try await brain.run {} }
    try await brain.submit("Send it")
    fake.stream.yield(Data(#"{"type":"response.created","response":{"id":"old"}}"#.utf8))
    fake.stream.yield(try playbackAction("send",frame:"f_1",review:true))
    for _ in 0..<5000 where asked == 0 { await Task.yield() }
    fake.stream.yield(Data(#"{"type":"session.input_transcript.delta","delta":"Wait"}"#.utf8))
    for _ in 0..<5000 where !fake.rows.contains(where:{ $0["type"] as? String == "interrupted_call" }) { await Task.yield() }
    clock.advance(.seconds(2))
    for _ in 0..<500 { await Task.yield() }
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == 1)
    // Yes arrives after the speech. It approves nothing, then or later.
    reply.finish()
    for _ in 0..<5000 where fake.captures < 2 { await Task.yield() }
    fake.stream.yield(Data(#"{"type":"response.created","response":{"id":"next"}}"#.utf8))
    fake.stream.yield(try playbackAction("again",frame:"f_2",review:true))
    for _ in 0..<5000 where asked < 2 { await Task.yield() }
    #expect(asked == 2 && executed == 0)
    fake.close()
    _ = try? await run.value
}

@MainActor @Test func approvalBeforeSpeechExpires() async throws {
    let rig = Rig()
    rig.brain.onSpeechInterruption = { true }
    try await rig.brain.submit("Send it")
    rig.created("old")
    rig.hold = true
    try rig.act("send",review:true)
    await rig.until { rig.held }
    #expect(rig.approvals == 1)
    rig.heard("Use the other one")
    await rig.drain()
    await rig.quiet()
    rig.created("new")
    rig.allow = false
    try rig.act("again",review:true)
    await rig.until { rig.approvals == 2 }
    #expect(rig.approvals == 2 && rig.executed == ["f_1"])
    await rig.finish()
}

@MainActor @Test func secondSpeechInterruptionRecoversAgain() async throws {
    let rig = Rig()
    try await rig.startSpeech("Use bold")
    await rig.quiet()
    rig.created("new")
    try await rig.interruptWithSpeech("Use italics",during:"held2")
    #expect(rig.creates == 2)
    await rig.quiet()
    #expect(rig.creates == 3 && rig.state.contains("“Use italics”"))
    rig.clock.advance(.seconds(3))
    await rig.drain()
    #expect(rig.creates == 3)
    rig.created("last")
    try rig.act("last-act")
    rig.completed("last")
    await rig.drain()
    #expect(rig.executed.count == 3 && rig.executed.last == "f_\(rig.fake.captures - 1)")
    #expect(rig.recoveries == ["armed","sent","armed","sent"])
    #expect(!rig.cancelled.contains("last"))
    await rig.finish()
}

// Take over first, so the old goal has a pending retry note of its own.
@MainActor @Test func speechReplacesOldGoalInRetry() async throws {
    let rig = Rig()
    try await rig.brain.submit("Type 1 to 500")
    rig.created("first")
    try await rig.startHeldAct("one")
    try await rig.takeover()
    #expect(rig.state.contains("Continue the request"))
    rig.created("second")
    try await rig.interruptWithSpeech("Use bold",during:"two")
    let before = rig.notes.count
    await rig.quiet()
    let creates = rig.creates
    rig.clock.advance(.seconds(20))
    await rig.until { rig.creates > creates }
    #expect(rig.creates == creates + 1)
    #expect(rig.notes.count == before + 2 && rig.state.contains("“Use bold”"))
    #expect(!rig.notes.dropFirst(before).contains { ($0["state"] as? String)?.contains("Continue the request") == true })
    rig.created("retry")
    try rig.act("retry-act")
    rig.completed("retry")
    await rig.drain()
    #expect(rig.executed.count == 3 && !rig.cancelled.contains("retry"))
    await rig.finish()
}

@MainActor @Test(arguments:["punctuation","blank","none","stale"]) func unusableSpeechSendsNothing(path: String) async throws {
    let rig = Rig()
    rig.brain.onSpeechInterruption = { true }
    try await rig.brain.submit("Work")
    rig.created("old")
    try await rig.startHeldAct()
    if path == "stale" { rig.heard("Use bold") }
    else {
        rig.emit(#"{"type":"input_audio_buffer.speech_started"}"#)
        if path != "none" { rig.heard(path == "blank" ? "  " : " . ") }
    }
    await rig.drain()
    // Words from before the Mac slept are too old to act on.
    rig.clock.advance(.seconds(path == "stale" ? 60 : 2))
    await rig.drain()
    #expect(rig.creates == 1 && rig.executed.count == 1)
    #expect(!rig.recoveries.contains("sent"))
    await rig.finish()
}

@MainActor @Test func idleSpeechIsLeftToTheService() async throws {
    let rig = Rig()
    rig.brain.onSpeechInterruption = { true }
    rig.emit(#"{"type":"session.started"}"#)
    rig.heard("Open Safari")
    await rig.drain()
    await rig.quiet()
    #expect(rig.creates == 0 && rig.recoveries.isEmpty)
    rig.delegated("a")
    rig.created("a")
    try rig.act("one")
    rig.completed("a")
    await rig.drain()
    #expect(rig.executed.count == 1)
    await rig.finish()
}

// The turn lock ends with new words: the next spoken request is the service's.
@MainActor @Test(arguments:[true,false]) func newWordsAfterRecoveryReachTheService(recovered: Bool) async throws {
    let rig = Rig()
    try await rig.startSpeech("Use bold")
    if recovered { await rig.quiet() } else { rig.delegated("new") }
    rig.created("new")
    rig.reply("new","Done")
    rig.heard("Now open Safari")
    rig.delegated("next")
    rig.created("next")
    await rig.drain()
    try rig.act("next-act")
    rig.completed("next")
    await rig.drain()
    #expect(!rig.cancelled.contains("next") && rig.executed.count == 2)
    await rig.finish()
}

// Live sometimes delegates again on its own. Nothing was said, so that
// response has no request behind it.
private extension Rig {
    var retirements: [Object] { fake.rows.filter { $0["type"] as? String == "delegation_retired" } }
    var retries: Int { fake.rows.filter { $0["type"] as? String == "silence_retry" }.count }
    func halt(_ id: String) {
        emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"stop","call_id":"\#(id)","arguments":"{}"}}"#)
    }
    func stopBySpeech() async throws {
        emit(#"{"type":"session.started"}"#)
        heard("Type 1 to 500")
        delegated("spoken")
        created("spoken")
        await until { fake.captures == 1 }
        try await interruptWithSpeech("Stop")
        completed("spoken")
        await quiet()
        created("recovery")
        halt("spoken-stop")
        completed("recovery")
        await drain()
        #expect(answers == ["Stopped by request"])
    }
}

// One second after an answer Live delegated again
// with nothing said. The service does not accept response.cancel, so that response kept running.
// The typed request that went out at the same moment was sent while it ran and never got a
// response of its own: the session sat silent until the limit. The unasked response is dropped
// as before, and when it ends with the typed request still unanswered, the request is asked again.
@MainActor @Test(arguments:["swallowed","answeredAnyway"])
func aTypedRequestSwallowedByAnUnaskedDelegationIsAskedAgain(order: String) async throws {
    let rig = Rig()
    rig.emit(#"{"type":"session.started"}"#)
    try await rig.brain.submit("Stage the exclusions and hold the draft")
    rig.created("first")
    rig.reply("first","The revision request is staged locally and unsent.")
    await rig.drain()
    try #require(rig.answers.count == 1)
    let correction = "Actually make that strictly under 20. Send the correction."
    rig.delegated("unasked")
    rig.created("unasked")
    await rig.until { rig.cancelled.contains("unasked") }
    try #require(rig.cancelled.contains("unasked"))
    try await rig.brain.submit(correction)
    await rig.drain()
    // Locally retired responses can still request a tool.
    #expect(!rig.fake.sent.contains { $0["type"] as? String == "response.cancel" })
    rig.emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"look","call_id":"stale-look","arguments":"{}"}}"#)
    rig.completed("unasked")
    await rig.drain()
    // Its call is answered as interrupted. It takes no screenshot and gets no reply of its own.
    #expect(rig.fake.rows.contains { $0["type"] as? String == "interrupted_call" && $0["call_id"] as? String == "stale-look" })
    #expect(!rig.fake.rows.contains { $0["type"] as? String == "result" && $0["call_id"] as? String == "stale-look" })
    #expect(rig.executed.isEmpty && rig.answers.count == 1 && rig.brain.currentRequest == correction)
    let creates = rig.creates
    if order == "answeredAnyway" {
        // The service does start the typed request's own response. Nothing is asked twice.
        rig.created("own")
        rig.reply("own","Corrected and sent.")
        await rig.drain()
    }
    rig.clock.advance(.seconds(3))
    await rig.until { rig.creates > creates || order == "answeredAnyway" }
    await rig.drain()
    let again = rig.fake.rows.filter { $0["type"] as? String == "merged_retry" }.count
    if order == "answeredAnyway" {
        #expect(again == 0 && rig.creates == creates && rig.answers.last == "Corrected and sent.")
        return
    }
    #expect(again == 1 && rig.creates == creates + 1)
    // The words themselves are not sent a second time.
    let texts = rig.fake.sent.compactMap { ((($0["item"] as? Object)?["content"] as? [Object])?.first?["text"]) as? String }
    #expect(texts.filter { $0 == correction }.count == 1 && texts.last == LiveBrain.mergedNote)
    rig.created("again")
    rig.reply("again","Corrected and sent.")
    await rig.drain()
    #expect(rig.answers.last == "Corrected and sent." && rig.answers.count == 2)
}

@MainActor @Test(arguments:["answered","acting"]) func wordlessDelegationCannotStop(path: String) async throws {
    let rig = Rig()
    try await rig.stopBySpeech()
    try await rig.brain.submit("What was the original end number?")
    rig.created("typed")
    if path == "answered" { rig.reply("typed","500") } else { try await rig.startHeldAct("typed-act") }
    await rig.drain()
    rig.delegated("wordless")
    rig.created("wordless")
    rig.halt("wrong")
    rig.completed("wordless")
    await rig.drain()
    #expect(rig.brain.currentRequest == "What was the original end number?")
    #expect(rig.answers == ["Stopped by request"] + (path == "answered" ? ["500"] : []))
    #expect(rig.retirements.count == 1)
    #expect(rig.retirements.first?["reason"] as? String == "no_words")
    #expect((rig.retirements.first?["response_tag"] as? String)?.count == 6)
    if path == "acting" {
        let creates = rig.creates
        rig.clock.advance(.seconds(5))
        await rig.until { rig.creates > creates }
        #expect(rig.executed.count == 2 && rig.creates == creates + 1)
        rig.completed("typed")
        rig.created("result")
        rig.reply("result","Done")
        await rig.drain()
        #expect(rig.answers.last == "Done")
    }
    // The session is still open.
    try await rig.brain.submit("Next")
    rig.created("next")
    rig.reply("next","Yes")
    await rig.drain()
    #expect(rig.answers.last == "Yes" && !rig.cancelled.contains("next"))
    await rig.finish()
}

@MainActor @Test(arguments:[true,false]) func delegationAfterAnswerNeedsWords(words: Bool) async throws {
    let rig = Rig()
    try await rig.brain.submit("Question")
    rig.created("typed")
    rig.reply("typed","500")
    await rig.drain()
    rig.heard(words ? "Now type it" : " . ")
    rig.delegated("next")
    rig.created("next")
    await rig.drain()
    try rig.act("next-act")
    rig.reply("next","Extra")
    await rig.drain()
    #expect(rig.executed.count == (words ? 1 : 0))
    #expect(rig.cancelled == (words ? [] : ["next"]))
    #expect(rig.retirements.count == (words ? 0 : 1))
    if !words { #expect(rig.answers == ["500"] && rig.creates == 1) }
    await rig.finish()
}

// The first request of a session is spoken. A second delegation adds nothing,
// whether the first response is running or waiting on its own tool result.
@MainActor @Test(arguments:["running","afterResult"]) func duplicateWordlessDelegationIsRetired(path: String) async throws {
    let rig = Rig()
    rig.emit(#"{"type":"session.started"}"#)
    rig.heard("Type a list")
    rig.delegated("spoken")
    rig.created("spoken")
    await rig.until { rig.fake.captures == 1 }
    await rig.drain()
    if path == "afterResult" {
        try rig.act("spoken-act")
        await rig.until { rig.creates == 1 }
        rig.completed("spoken")
    }
    rig.delegated("duplicate")
    rig.created("duplicate")
    try rig.act("duplicate-act")
    rig.halt("duplicate-stop")
    rig.reply("duplicate","Extra")
    await rig.drain()
    #expect(rig.executed.count == (path == "running" ? 0 : 1) && rig.answers.isEmpty)
    if path == "running" { try rig.act("spoken-act"); rig.completed("spoken") }
    rig.created("result")
    rig.reply("result","Done")
    await rig.drain()
    #expect(rig.executed == ["f_1"] && rig.answers == ["Done"])
    #expect(rig.cancelled == ["duplicate"])
    await rig.finish()
}

// Words can only restore a delegation of the same turn.
@MainActor @Test(arguments:["typed","takeover"]) func laterWordsDoNotRestoreWordlessDelegation(boundary: String) async throws {
    let rig = Rig()
    try await rig.brain.submit("Question")
    rig.created("first")
    rig.reply("first","500")
    rig.delegated("wordless")
    await rig.drain()
    if boundary == "typed" { try await rig.brain.submit("Next") } else { try await rig.takeover() }
    rig.heard("please")
    await rig.drain()
    rig.created("wordless")
    try rig.act("wordless-act")
    rig.halt("wrong")
    rig.completed("wordless")
    await rig.drain()
    #expect(rig.executed.isEmpty && rig.answers == ["500"] && rig.cancelled == ["wordless"])
    await rig.finish()
}

@MainActor @Test(arguments:["speech","takeover","result"]) func slowResponseIsNotRetried(path: String) async throws {
    let rig = Rig()
    if path == "speech" {
        try await rig.startSpeech("Continue only through 120")
        await rig.quiet()
    } else {
        try await rig.brain.submit("Type 1 to 500")
        rig.created("old")
        if path == "takeover" {
            try await rig.startHeldAct()
            try await rig.takeover()
        } else { try rig.act("one") }
        await rig.until { rig.creates == 2 }
        rig.completed("old")
    }
    rig.created("slow")
    await rig.drain()
    let frames = rig.fake.captures
    for _ in 0..<3 { rig.clock.advance(.seconds(20)); await rig.drain() }
    #expect(rig.retries == 0 && rig.creates == 2 && rig.fake.captures == frames)
    rig.fake.stream.yield(try playbackAction("slow-act",frame:"f_\(frames)"))
    rig.completed("slow")
    await rig.drain()
    #expect(rig.executed == ["f_1","f_\(frames)"] && !rig.cancelled.contains("slow"))
    await rig.finish()
}

@MainActor @Test(arguments:["speech","takeover"]) func unansweredCreateIsRetriedOnce(path: String) async throws {
    let rig = Rig()
    if path == "speech" {
        try await rig.startSpeech("Use bold")
        await rig.quiet()
    } else {
        try await rig.brain.submit("Work")
        rig.created("old")
        try await rig.startHeldAct()
        try await rig.takeover()
    }
    rig.completed("old")
    await rig.drain()
    rig.clock.advance(.milliseconds(19_999))
    await rig.drain()
    #expect(rig.retries == 0 && rig.creates == 2)
    rig.clock.advance(.milliseconds(1))
    await rig.drain()
    #expect(rig.retries == 1 && rig.creates == 3)
    // The late response saw the older frame. Its act is refused once, then work goes on.
    let old = rig.fake.captures - 1
    rig.created("late")
    rig.fake.stream.yield(try playbackAction("late-act",frame:"f_\(old)"))
    await rig.drain()
    #expect(rig.executed.count == 1 && rig.creates == 4)
    try rig.act("fresh-act")
    rig.completed("late")
    await rig.drain()
    #expect(rig.executed == ["f_1","f_\(old + 1)"] && !rig.cancelled.contains("late"))
    await rig.finish()
}

// Physical takeover while Tandem types. The real executor posts to a sink,
// which uses the Mac after a chosen number of key-downs.
@MainActor private final class TypingDesk {
    final class Sink: EventPoster {
        var downs = 0, onDown: ((Int) -> Void)?
        func post(_ event: OSEvent) throws {
            guard event.kind == .keyDown || event.kind == .mouseDown else { return }
            downs += 1
            onDown?(downs)
        }
    }
    let fake = Playback(), clock = ManualClock(), sink = Sink()
    let executor: TandemInput.Executor, loop: Loop, brain: LiveBrain
    private let run: Task<String,Error>

    init() {
        let fake = fake, executor = TandemInput.Executor(testSink:sink)
        let loop = Loop(executor:executor,log:fake)
        let map = Mapping(shotW:100,shotH:100,display:DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1))
        let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ act,_ in
            let ticket = executor.generation
            do { for command in act.commands { try await executor.execute(command!,mapping:map,ticket:ticket) } }
            catch InputFailure.interrupted {}
            try loop.checkInput()
            return BatchResult([.ok])
        },confirm:{ _ in false })
        brain.clock = clock
        brain.onAnswer = { _ in }
        loop.onPause = { _ in }
        loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
        self.executor = executor
        self.loop = loop
        self.brain = brain
        run = Task { try await brain.run {} }
    }
    func finish() async { loop.stop(); fake.close(); _ = try? await run.value }
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    func settle() async { for _ in 0..<500 { await Task.yield() } }
    func useMac() { executor.observe(.init(kind:.mouseMove,time:1)) }
    func act(_ id: String, _ commands: [Object]) throws {
        let arg: Object = ["frame_id":"f_\(fake.captures)","commands":commands]
        let item: Object = ["type":"function_call","call_id":id,"name":"act",
                            "arguments":String(decoding:try JSONSerialization.data(withJSONObject:arg),as:UTF8.self)]
        fake.stream.yield(try JSONSerialization.data(withJSONObject:["type":"response.output_item.done","item":item] as Object))
    }
    func start() async throws {
        try await loop.submit("Work")
        emit(#"{"type":"response.created","response":{"id":"r1"}}"#)
    }
    // The Mac is used at this key-down or click, counted from the start of the act.
    func interrupt(_ id: String, _ commands: [Object], at stop: Int) async throws {
        let first = sink.downs
        sink.onDown = { [unowned self] in if $0 == first + stop { useMac() } }
        try act(id,commands)
        for _ in 0..<20_000 where !loop.paused { await Task.yield() }
        try #require(loop.paused)
        await settle()
        sink.onDown = nil
    }
    func recheck() async throws {
        try #require(loop.resume(control:.quiet))
        try await loop.reassess()
    }
    // Exactly what the model received with the last frame.
    func note() throws -> Object {
        let items = fake.sent.compactMap { ($0["item"] as? Object)?["content"] as? [Object] }
        let text = try #require(items.last { $0.count == 2 }?.first?["text"] as? String)
        let payload = try #require(JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object)
        return payload["takeover"] as? Object ?? [:]
    }
    func check(_ tail: String?, _ count: Int? = nil, _ line: Int = #line) throws {
        let note = try note(), at = SourceLocation(fileID:#fileID,filePath:#filePath,line:line,column:1)
        #expect(note["typed_tail"] as? String == tail,sourceLocation:at)
        #expect(note["typed_count"] as? Int == count,sourceLocation:at)
        #expect((note["state"] as? String)?.contains("typed_tail") == (tail != nil),sourceLocation:at)
    }
}
private func typing(_ text: String) -> Object { ["do":"type","text":text] }

@MainActor @Test func takeoverNoteReportsWhatTandemTyped() async throws {
    let desk = TypingDesk()
    try await desk.start()
    try await desk.interrupt("a",[typing("zq\nzw\nzk\nzj\nzy")],at:7)
    let before = desk.fake.rows.count, sent = desk.fake.sent.count
    try await desk.recheck()
    try desk.check("zq\nzw\nz",7)
    let state = try #require(try desk.note()["state"] as? String)
    #expect(!state.contains("\n") && !state.contains("zw"))
    for part in ["last characters Tandem itself sent","not proof","next to them","Keep all user edits"] { #expect(state.contains(part)) }
    for word in ["delete","remove","replace","undo"] { #expect(!state.lowercased().contains(word)) }
    // Letters no UUID or timestamp contains. Neither the local row nor the serialized outbound event may show it.
    let rows = desk.fake.rows.dropFirst(before).filter { $0["takeover"] != nil }
    #expect(rows.count == 1)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:url) }
    let log = try EventLog(url:url,secret:"unused")
    for row in rows { log.write("local",row) }
    for event in desk.fake.sent.dropFirst(sent) { log.write("send",event) }
    let text = try String(contentsOf:url,encoding:.utf8)
    #expect(!String(describing:rows).contains("zw") && !text.contains("zw"))
    #expect(text.contains("typed_count") && text.contains("previous_request"))
    await desk.finish()
}

@MainActor @Test(arguments:[23,24,25,40]) func typedTailIsBounded(count: Int) async throws {
    let desk = TypingDesk()
    let text = String((0..<60).map { Character(UnicodeScalar(UInt8(65 + $0 % 50))) })
    try await desk.start()
    try await desk.interrupt("a",[typing(text)],at:count)
    try await desk.recheck()
    try desk.check(String(text.prefix(count).suffix(24)),count)
    await desk.finish()
}

@MainActor @Test func typedTailKeepsGraphemesWhole() async throws {
    let desk = TypingDesk()
    let family = "👩🏽‍💻", accent = "e\u{301}"
    let text = "ab" + family + accent + String(repeating:"x",count:22) + accent + family + "end"
    try await desk.start()
    // The cut falls between the first emoji and the first accent, then in the run.
    try await desk.interrupt("a",[typing(text)],at:27)
    try await desk.recheck()
    try desk.check(accent + String(repeating:"x",count:22) + accent,27)
    let tail = try #require(try desk.note()["typed_tail"] as? String)
    #expect(Array(tail.unicodeScalars) == Array((accent + String(repeating:"x",count:22) + accent).unicodeScalars))
    desk.emit(#"{"type":"response.completed","response":{"id":"r1"}}"#)
    desk.emit(#"{"type":"response.created","response":{"id":"r2"}}"#)
    try await desk.interrupt("b",[typing("z" + family + "q")],at:2)
    try await desk.recheck()
    try desk.check("z" + family,2)
    await desk.finish()
}

@MainActor @Test(arguments:["secondType","key","click","partialCharacter","finished"])
func typedTailBelongsToTheInterruptedCommand(path: String) async throws {
    let desk = TypingDesk()
    let click: Object = ["do":"click","x":5,"y":5], key: Object = ["do":"key","chord":"left"]
    try await desk.start()
    switch path {
    case "secondType": try await desk.interrupt("a",[typing("first"),typing("second")],at:8)
    case "key": try await desk.interrupt("a",[typing("first"),key],at:6)
    case "click": try await desk.interrupt("a",[click,typing("first")],at:1)
    case "partialCharacter":
        // One character too long for one key event, so none was completed.
        try await desk.interrupt("a",[typing("e" + String(repeating:"\u{301}",count:40))],at:1)
        #expect(desk.executor.postedCharacters == 0)
    default:
        try desk.act("a",[typing("first")])
        await desk.settle()
        desk.useMac()
        #expect(throws:InputFailure.interrupted) { try desk.loop.checkInput() }
    }
    try await desk.recheck()
    if path == "secondType" { try desk.check("sec",3) } else {
        try desk.check(nil)
        #expect(try desk.note()["state"] as? String == "The user paused Tandem by using the Mac. Input is now quiet. Continue the request: check this new frame, since work may already be complete. Keep all user edits and finish only what is still missing. Ask only if continuing is unsafe or unclear. No prior approval carries over.")
        #expect(Set(try desk.note().keys) == ["previous_request","state"])
    }
    await desk.finish()
}

@MainActor @Test func silenceRetryRepeatsTypedTail() async throws {
    let desk = TypingDesk()
    try await desk.start()
    try await desk.interrupt("a",[typing("44\n45")],at:4)
    try await desk.recheck()
    let frames = desk.fake.captures
    desk.clock.advance(.seconds(20))
    for _ in 0..<5000 where desk.fake.captures == frames { await Task.yield() }
    #expect(desk.fake.captures == frames + 1)
    try desk.check("44\n4",4)
    #expect(!desk.fake.rows.contains { ($0["takeover"] as? Object)?["typed_tail"] != nil })
    await desk.finish()
}

// A second takeover before any tool still concerns the same fragment. An
// accepted tool call or an answer ends it.
@MainActor @Test(arguments:["waiting","rechecked","key","type","look","reply"]) func typedTailExpires(path: String) async throws {
    let desk = TypingDesk()
    try await desk.start()
    try await desk.interrupt("a",[typing("44\n45")],at:4)
    if path != "waiting" { try await desk.recheck(); try desk.check("44\n4",4) }
    desk.emit(#"{"type":"response.completed","response":{"id":"r1"}}"#)
    if !["waiting","rechecked"].contains(path) { desk.emit(#"{"type":"response.created","response":{"id":"r2"}}"#) }
    switch path {
    case "waiting", "rechecked", "look", "reply":
        if path == "look" {
            desk.emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"look","call_id":"b","arguments":"{}"}}"#)
        }
        if path == "reply" { desk.emit(#"{"type":"response.output_text.done","text":"Done"}"#) }
        await desk.settle()
        if path == "waiting" { try #require(desk.loop.resume(control:.quiet)) }
        desk.useMac()
        #expect(throws:InputFailure.interrupted) { try desk.loop.checkInput() }
    case "key": try await desk.interrupt("b",[["do":"key","chord":"left"]],at:1)
    default: try await desk.interrupt("b",[typing("99 100")],at:2)
    }
    try await desk.recheck()
    if path == "type" { try desk.check("99",2) }
    else if ["waiting","rechecked"].contains(path) { try desk.check("44\n4",4) }
    else { try desk.check(nil) }
    await desk.finish()
}

@MainActor @Test(arguments:["typed","typedPaused","speech","stop"]) func newRequestDropsTypedTail(path: String) async throws {
    let desk = TypingDesk()
    try await desk.start()
    try await desk.interrupt("a",[typing("44\n45")],at:4)
    if path == "typedPaused" { try #require(desk.loop.resume(control:.quiet)) }
    else { try await desk.recheck(); try desk.check("44\n4",4) }
    let frames = desk.fake.captures
    switch path {
    case "speech":
        desk.emit(#"{"type":"session.input_transcript.delta","delta":"Use bold"}"#)
        await desk.settle()
        // The unanswered recheck repeats its note, now without the old text.
        desk.clock.advance(.seconds(20))
    case "stop":
        desk.emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"stop","call_id":"halt","arguments":"{}"}}"#)
        await desk.settle()
        try await desk.loop.submit("Next")
    default: try await desk.loop.submit("Use commas")
    }
    for _ in 0..<5000 where desk.fake.captures == frames { await Task.yield() }
    await desk.settle()
    #expect(desk.fake.captures > frames)
    #expect(try desk.note()["typed_tail"] == nil && desk.note()["typed_count"] == nil)
    #expect(try (desk.note()["state"] as? String)?.contains("typed_tail") != true)
    await desk.finish()
}

@MainActor @Test func speechNoteNeverReportsTypedTail() async throws {
    let desk = TypingDesk()
    desk.loop.onSpeechStandby = {}
    try await desk.start()
    let first = desk.sink.downs
    desk.sink.onDown = { [unowned desk] in
        if $0 == first + 4 { desk.emit(#"{"type":"session.input_transcript.delta","delta":"Use bold"}"#) }
    }
    try desk.act("a",[typing(String(repeating:"4",count:400))])
    for _ in 0..<20_000 where !desk.fake.rows.contains(where:{ $0["type"] as? String == "interrupted_call" }) { await Task.yield() }
    await desk.settle()
    desk.clock.advance(.seconds(2))
    await desk.settle()
    let note = try desk.note(), posted = desk.executor.postedCharacters
    #expect(posted > 0 && posted < 400)
    #expect(Set(note.keys) == ["previous_request","posted_characters","current_request","state"])
    #expect(note["state"] as? String == "The user spoke and the action was interrupted. Characters posted: \(posted). The user's new request, in their words: “Use bold” If they ask to stop, call stop. Honor a pause, refusal or replacement immediately. For a question or aside, answer briefly and continue unfinished work. Apply corrections and preserve unaffected tasks. If unclear, ask before acting. Verify prior effects on the new frame. No prior approval carries over.")
    await desk.finish()
}

// Screen-change observation, an experiment that is off by default. The screen
// is a function of time, sampled on the injected clock.
@MainActor private final class Screen {
    let clock = ManualClock()
    let start: ContinuousClock.Instant
    var pixels: (Int) -> [UInt32] = { _ in Screen.blank }
    private(set) var samples = [Int]()
    nonisolated static let blank = Array(repeating:UInt32(0),count:2000)
    nonisolated static func showing(_ count: Int, _ value: UInt32 = 1) -> [UInt32] {
        Array(repeating:value,count:count) + Array(repeating:0,count:2000 - count)
    }
    init() { start = clock.now }
    var ms: Int { Int((clock.now - start) / .milliseconds(1)) }
    func sample() -> [UInt32] { samples.append(ms); return pixels(ms) }
    // The watcher sleeps for at most 20 ms at a time.
    func advance(_ total: Int, until done: () -> Bool = { false }) async {
        for _ in 0..<total/20 where !done() {
            for _ in 0..<60 where !clock.waiting(in:.milliseconds(20)) && !done() { await Task.yield() }
            if !done() { clock.advance(.milliseconds(20)) }
        }
        for _ in 0..<60 { await Task.yield() }
    }
    func watch(_ window: Int, prior: [UInt32]? = nil) async throws -> (ScreenChange, Int) {
        var result: ScreenChange?
        let work = Task { result = try await Capture.watch(window,prior:prior,clock:clock,proceed:{ true },sample:sample) }
        await advance(9000) { result != nil }
        if result == nil { work.cancel() }
        try await work.value
        return (try #require(result),ms)
    }
}

@MainActor @Test func observationReturnsAfterChangeSettles() async throws {
    let screen = Screen()
    screen.pixels = { $0 < 1000 ? Screen.blank : Screen.showing(50) }
    let (seen,end) = try await screen.watch(5000)
    // Baseline at 720, first different sample at 1080, three quiet samples after it.
    #expect(seen == ScreenChange(.changed,changeMs:360,totalMs:1620) && end == 1620)
}

@MainActor @Test func staticScreenNeverWakesObservation() async throws {
    for _ in 0..<10 {
        let screen = Screen()
        #expect(try await screen.watch(5000) == (ScreenChange(.timeout,totalMs:5000),5000))
        #expect(screen.samples.last == 5000)
    }
}

// The limit is two of 2000 pixels, as in the ordinary quiet check. A larger
// flash that goes back is not a change either, so the watch goes on.
@MainActor @Test(arguments:["blink","flash","flashThenChange","lateFlash"]) func flashesAreIgnored(kind: String) async throws {
    let screen = Screen()
    screen.pixels = { ms in
        if kind == "blink" { return ms / 500 % 2 == 0 ? Screen.blank : Screen.showing(2) }
        if kind == "flashThenChange" && ms >= 3000 { return Screen.showing(80) }
        return (kind == "lateFlash" ? 4600..<4700 : 1000..<1200).contains(ms) ? Screen.showing(50) : Screen.blank
    }
    let (seen,end) = try await screen.watch(5000)
    switch kind {
    // The flash is over, but there was no time to see the screen settle.
    case "lateFlash": #expect(seen.outcome == .changing && end == 5000)
    case "flashThenChange": #expect(seen == ScreenChange(.changed,changeMs:2340,totalMs:3600))
    default: #expect(seen == ScreenChange(.timeout,totalMs:5000) && end == 5000)
    }
}

@MainActor @Test(arguments:[0,1000,4900],[true,false]) func endlessMotionEndsAtTheDeadline(onset: Int, prior: Bool) async throws {
    let screen = Screen()
    screen.pixels = { $0 < onset ? Screen.blank : Screen.showing(50,UInt32($0 + 1)) }
    let (seen,end) = try await screen.watch(5000,prior:prior ? Screen.blank : nil)
    #expect(seen.outcome == .changing && seen.totalMs == 5000 && end == 5000)
}

@MainActor @Test(arguments:[true,false]) func changeOnsetSweep(prior: Bool) async throws {
    // Samples fall on multiples of 180 ms, plus the deadline.
    for onset in [721,800,899,900,901,1000,1150,1259,1260,4319,4320,4321,4500,4680,4900,4999,5000,5001] {
        let screen = Screen()
        screen.pixels = { $0 < onset ? Screen.blank : Screen.showing(50) }
        let (seen,end) = try await screen.watch(5000,prior:prior ? Screen.blank : nil)
        // Seen at 4320, a change has just enough time to settle.
        #expect(seen.outcome == (onset <= 4320 ? .changed : onset <= 5000 ? .changing : .timeout),"onset \(onset)")
        #expect(end <= 5000 && seen.totalMs == end && seen.prior == prior)
        if seen.outcome == .changed { #expect(end - onset >= 540 && end - onset < 720 && screen.samples.last == end) }
    }
}

// Without an earlier settled image, a change before the baseline is missed.
@MainActor @Test(arguments:[-1000,100,300,700]) func changeAroundTheCallNeedsPriorImage(onset: Int) async throws {
    for prior in [true,false] {
        let screen = Screen()
        screen.pixels = { $0 < onset ? Screen.blank : Screen.showing(50) }
        let (seen,end) = try await screen.watch(5000,prior:prior ? Screen.blank : nil)
        let first = [-1000:0,100:180,300:360,700:720][onset]!
        if prior { #expect(seen == ScreenChange(.changed,changeMs:first,totalMs:first + 540,prior:true) && end == first + 540) }
        else { #expect(seen == ScreenChange(.timeout,totalMs:5000)) }
    }
}

@MainActor @Test func shortWindowNeedsPriorImage() async throws {
    let screen = Screen()
    #expect(try await screen.watch(300).0 == ScreenChange(.changing,totalMs:300))
    #expect(try await Screen().watch(300,prior:Screen.blank).0 == ScreenChange(.timeout,totalMs:300,prior:true))
    // An image of another size is no baseline.
    #expect(try await Screen().watch(300,prior:[0,0]).0 == ScreenChange(.changing,totalMs:300))
}

@MainActor @Test(arguments:["static","change","motion"],[true,false]) func watchNeverOutlivesItsWindow(kind: String, prior: Bool) async throws {
    for window in Array(stride(from:0,through:5000,by:220)) + [540,720,5000] {
        let screen = Screen()
        screen.pixels = { kind == "static" || $0 < 400 ? Screen.blank : Screen.showing(50,kind == "motion" ? UInt32($0) : 1) }
        let (seen,end) = try await screen.watch(window,prior:prior ? Screen.blank : nil)
        #expect(seen.totalMs <= window && end <= window)
        #expect(seen.settled == [.changed,.timeout].contains(seen.outcome))
        // Quiet takes four samples to prove. A timeout needs a baseline.
        if !prior && window < 720 { #expect(seen.outcome == .changing && end == window) }
        if kind == "static" && prior { #expect(seen.outcome == .timeout && end == window) }
    }
}

@MainActor private final class ObserveDesk {
    let fake = Playback(), sink = ClickSink(), screen = Screen()
    let executor: TandemInput.Executor, loop: Loop, brain: LiveBrain
    var watches = 0, executed = [String](), answers = [String]()
    var stable = true
    let area = Area()
    private var run: Task<String,Error>?

    final class Area: Boundary {
        var context = "", region = CGRect(x:0,y:0,width:100,height:100)
        func check(_ act: Act) {}
        func validate(_ event: OSEvent) {}
        func observed(_ act: Act, _ result: BatchResult) async {}
    }

    // remembers: screenshots taken after a settled screen can serve as a baseline.
    init(on: Bool = true, remembers: Bool = false, silence: Duration = .seconds(20)) {
        let executor = TandemInput.Executor(testSink:sink)
        let loop = Loop(executor:executor,log:fake,boundary:area), screen = screen, fake = fake
        weak var desk: ObserveDesk?
        let brain = LiveBrain(transport:fake,log:fake,silenceDelay:silence,settle:{ desk?.stable ?? false },capture:{
            let shot = fake.shot()
            if remembers { loop.remember(shot.frame.id,screen.pixels(screen.ms)) }
            return shot
        },execute:{ act,_ in
            desk?.executed.append(act.frame_id)
            for case .wait(let ms)? in act.commands { try await screen.clock.sleep(until:screen.clock.now + .milliseconds(ms)) }
            try loop.checkInput()
            return BatchResult([.ok])
        },confirm:{ _ in false })
        brain.clock = screen.clock
        brain.onAnswer = { desk?.answers.append($0) }
        if on {
            brain.observe = { ms, prior in
                desk?.watches += 1
                return try await loop.observe(ms,prior:prior,clock:screen.clock,sample:screen.sample)
            }
        }
        loop.onPause = { _ in }
        loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
        self.executor = executor
        self.loop = loop
        self.brain = brain
        desk = self
        run = Task { try await brain.run {} }
    }
    func finish() async { loop.stop(); fake.close(); _ = try? await run?.value }
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    func settle() async { for _ in 0..<300 { await Task.yield() } }
    func call(_ id: String, _ name: String, _ arguments: Object) throws {
        let item: Object = ["type":"function_call","call_id":id,"name":name,
                            "arguments":String(decoding:try JSONSerialization.data(withJSONObject:arguments),as:UTF8.self)]
        fake.stream.yield(try JSONSerialization.data(withJSONObject:["type":"response.output_item.done","item":item] as Object))
    }
    func look(_ id: String, _ ms: Any? = 5000) async throws {
        try call(id,"look",ms.map { ["change_ms":$0] } ?? [:])
        await settle()
    }
    func act(_ id: String, _ frame: String, _ command: Object = ["do":"type","text":"x"]) async throws {
        try call(id,"act",["frame_id":frame,"commands":[command]])
        await settle()
    }
    func start() async throws {
        try await loop.submit("Work")
        emit(#"{"type":"response.created","response":{"id":"r1"}}"#)
    }
    func outputs(_ id: String) -> [Object] {
        fake.sent.compactMap { $0["item"] as? Object }.filter { $0["call_id"] as? String == id }.compactMap {
            guard let text = ($0["output"] as? [Object])?.first?["text"] as? String else { return nil }
            return try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object
        }
    }
    var states: [String] {
        fake.rows.filter { $0["type"] as? String == "observation" }.map {
            ($0["state"] as? String ?? "") + (($0["reason"] as? String).map { ":" + $0 } ?? "")
        }
    }
    var creates: Int { fake.sent.filter { $0["type"] as? String == "response.create" }.count }
    var retries: Int { fake.rows.filter { $0["type"] as? String == "silence_retry" }.count }
}

@MainActor @Test(arguments:["changed","timeout","changing"]) func observationReturnsFreshFrame(outcome: String) async throws {
    let desk = ObserveDesk()
    desk.screen.pixels = { ms in
        outcome == "timeout" || ms < 1000 ? Screen.blank : Screen.showing(50,outcome == "changing" ? UInt32(ms) : 1)
    }
    try await desk.start()
    try await desk.look("a")
    await desk.screen.advance(8000) { desk.creates == 2 }
    let result = try #require(desk.outputs("a").first)
    #expect(desk.outputs("a").count == 1 && desk.fake.captures == 2)
    #expect(result["change"] as? String == outcome && result["frame_id"] as? String == "f_2")
    #expect(result["screen_changing"] as? Bool == (outcome == "changing"))
    #expect((result["note"] as? String)?.contains("does not confirm") == (outcome == "changed" ? nil : true))
    #expect(desk.screen.ms == (outcome == "changed" ? 1620 : 5000))
    #expect(desk.states == ["started",outcome] && desk.sink.events.isEmpty && desk.executor.heldCount == 0)
    let row = try #require(desk.fake.rows.last { $0["type"] as? String == "observation" })
    #expect(row["total_ms"] as? Int == desk.screen.ms && row["change_after_ms"] as? Int == (outcome == "timeout" ? nil : 360))
    #expect(row["baseline"] as? String == "fresh")
    await desk.finish()
}

@MainActor @Test func observationRequiresItsFrame() async throws {
    let desk = ObserveDesk()
    try await desk.start()
    try await desk.look("a",1000)
    await desk.screen.advance(2000) { desk.creates == 2 }
    try await desk.act("old","f_1")
    #expect(desk.executed.isEmpty && desk.outputs("old").first?["reason"] as? String == "stale_frame")
    try await desk.act("new","f_2")
    try await desk.act("new","f_2")
    #expect(desk.executed == ["f_2"])
    await desk.finish()
}

@MainActor @Test(arguments:[true,false]) func explicitWaitIsNeverShortened(on: Bool) async throws {
    let desk = ObserveDesk(on:on)
    desk.screen.pixels = { $0 < 720 ? Screen.blank : Screen.showing(50) }
    try await desk.start()
    try await desk.act("a","f_1",["do":"wait","ms":3000])
    desk.screen.clock.advance(.milliseconds(2999))
    await desk.settle()
    #expect(desk.executed == ["f_1"] && desk.creates == 1 && desk.outputs("a").isEmpty)
    desk.screen.clock.advance(.milliseconds(1))
    await desk.settle()
    #expect(desk.creates == 2 && desk.watches == 0 && desk.states.isEmpty)
    let map = Mapping(shotW:100,shotH:100,display:DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1))
    #expect(try EventPlanner.plan(.wait(3000),mapping:map) == [OSEvent(.sleep,ms:3000)])
    await desk.finish()
}

@MainActor @Test(arguments:["input","button","escape","shortcut","speech","typed","mute","voice","end"],[400,1300])
func observationEndsPromptly(route: String, at time: Int) async throws {
    let desk = ObserveDesk()
    // The change is under way, so a late result would be ready soon.
    desk.screen.pixels = { $0 < 1000 ? Screen.blank : Screen.showing(50) }
    try await desk.start()
    try await desk.look("a")
    await desk.screen.advance(time)
    #expect(desk.states == ["started"] && desk.outputs("a").isEmpty)
    let captures = desk.fake.captures
    switch route {
    case "input": desk.executor.observe(.init(kind:.mouseMove,time:1))
    case "button": desk.loop.stop("Stopped",control:.button)
    case "escape", "shortcut":
        for time in route == "escape" ? [1.0,1.1] : [1.0] {
            var key = ObservedInput(kind:.keyDown,keyCode:route == "escape" ? 53 : 47,time:time)
            if route == "shortcut" { key.flags = Keys.flags(for:["cmd","shift"]) }
            desk.executor.observe(key)
            if route == "escape" { desk.executor.observe(.init(kind:.keyUp,keyCode:53,time:time + 0.01)) }
        }
        #expect(desk.executor.stopReason != nil)
    case "speech": desk.emit(#"{"type":"session.input_transcript.delta","delta":"Use bold"}"#)
    case "typed": try await desk.loop.submit("Other work")
    case "mute": desk.loop.setMicrophoneMuted(true)
    case "voice": desk.emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"stop","call_id":"halt","arguments":"{}"}}"#)
    default: desk.brain.close()
    }
    await desk.settle()
    // One check interval at most, well inside a 180 ms sample.
    desk.screen.clock.advance(.milliseconds(20))
    await desk.settle()
    let reason = ["input":"user_input","speech":"speech","typed":"typed","mute":"mute","voice":"stop"][route] ?? "end"
    #expect(desk.states == ["started","cancelled:" + reason])
    #expect(desk.sink.events.isEmpty && desk.executor.heldCount == 0)
    let samples = desk.screen.samples.count
    if route == "mute" {
        // Muting never ended a task. The model gets the current frame at once.
        #expect(desk.outputs("a").first?["change"] as? String == "cancelled")
        #expect(desk.fake.captures == captures + 1 && desk.creates == 2)
    } else {
        #expect(!desk.outputs("a").contains { $0["change"] != nil })
        #expect(desk.outputs("a").count == (reason == "end" ? 0 : 1))
        if reason != "end" { #expect(desk.outputs("a").first?["status"] as? String == "interrupted") }
        #expect(desk.loop.paused == (route == "input"))
    }
    desk.screen.clock.advance(.milliseconds(180))
    await desk.settle()
    #expect(desk.screen.samples.count == samples && desk.outputs("a").count <= 1)
    if route == "typed" {
        #expect(desk.brain.currentRequest == "Other work" && desk.creates == 2)
        desk.emit(#"{"type":"response.completed","response":{"id":"r1"}}"#)
        desk.emit(#"{"type":"response.created","response":{"id":"r2"}}"#)
        try await desk.act("late","f_1")
        #expect(desk.executed.isEmpty)
        try await desk.act("next","f_\(desk.fake.captures)")
        #expect(desk.executed.count == 1)
    }
    if route == "input" {
        try #require(desk.loop.resume(control:.quiet))
        try await desk.loop.reassess()
        try await desk.act("late","f_1")
        #expect(desk.executed.isEmpty)
    }
    await desk.finish()
}

@MainActor @Test(arguments:["observe","mixed"]) func observationsShareTheWaitLimit(kind: String) async throws {
    let desk = ObserveDesk()
    try await desk.start()
    for i in 1...5 {
        if kind == "mixed" && i == 2 {
            try await desk.act("w\(i)","f_\(desk.fake.captures)",["do":"wait","ms":0])
        } else {
            try await desk.look("w\(i)",800)
            await desk.screen.advance(1000) { desk.creates == i + 1 }
        }
        #expect(desk.creates == i + 1)
        #expect((desk.outputs("w\(i)").first?["note"] as? String)?.contains("Wait limit") == (i > 3 ? true : kind == "mixed" && i == 2 ? nil : false))
    }
    #expect(desk.watches == (kind == "mixed" ? 2 : 3))
    // Real work restores the allowance.
    try await desk.act("work","f_\(desk.fake.captures)")
    try await desk.look("again",800)
    #expect(desk.watches == (kind == "mixed" ? 3 : 4))
    await desk.finish()
}

@MainActor @Test(arguments:[true,false]) func silenceRetryAroundObservation(answered: Bool) async throws {
    let desk = ObserveDesk(silence:.seconds(1))
    try await desk.start()
    // The first tool result arms the retry. It would fire five times during the look.
    try await desk.act("first","f_1")
    try await desk.look("a")
    await desk.screen.advance(5000) { desk.creates == 3 }
    #expect(desk.retries == 0 && desk.creates == 3 && desk.screen.ms == 5000)
    desk.emit(#"{"type":"response.completed","response":{"id":"r1"}}"#)
    if answered {
        desk.emit(#"{"type":"response.created","response":{"id":"r2"}}"#)
        desk.emit(#"{"type":"response.created","response":{"id":"r3"}}"#)
    }
    await desk.settle()
    desk.screen.clock.advance(.seconds(20))
    await desk.settle()
    #expect(desk.retries == (answered ? 0 : 1))
    await desk.finish()
}

@MainActor @Test(arguments:["off","absent","zero","negative","text","large"]) func observationIsOptional(kind: String) async throws {
    let desk = ObserveDesk(on:kind != "off")
    try await desk.start()
    let value: Any? = ["off":3000,"zero":0,"negative":-5,"text":"soon","large":60000][kind]
    try await desk.look("a",value)
    if kind == "large" {
        await desk.screen.advance(8000) { desk.creates == 2 }
        #expect(desk.screen.ms == 5000 && desk.watches == 1)
    } else {
        #expect(desk.creates == 2 && desk.watches == 0 && desk.states.isEmpty)
        #expect(desk.outputs("a").first?["change"] == nil && desk.outputs("a").first?["frame_id"] as? String == "f_2")
        // An older recent frame is still accepted, as before.
        try await desk.act("old","f_1")
        #expect(desk.executed == ["f_1"])
    }
    await desk.finish()
}

@MainActor @Test func observationSchemaIsOptIn() throws {
    func encoded(_ settings: ModelSettings) throws -> String {
        String(decoding:try JSONSerialization.data(withJSONObject:Prompt.config(settings:settings),options:[.sortedKeys]),as:UTF8.self)
    }
    #expect(!ModelSettings().observeChange && !Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:Playback()).settings.observeChange)
    let off = try encoded(.init())
    // Keep the grouping contract in the model's tool description.
    #expect(off.contains("Group independent, reversible single left clicks"))
    let configurationHash = SHA256.hash(data:Data(off.utf8)).map { String(format:"%02x",$0) }.joined()
    #expect(off.contains("routine_send") && off.contains("ordinary messages and assistant prompts"))
    #expect(off.contains("Never ask for a second approval by voice"))
    #expect(off.contains("Draft first, then submit separately on the new frame"))
    #expect(off.contains("group type and a safe click"))
    #expect(off.contains("then focus another text field or click a visible safe form button"))
    #expect(off.contains("Never treat silence as permission"))
    #expect(off.contains("Verify delivery in the receiving app"))
    #expect(off.contains("Default to 5 seconds even for an exact message"))
    #expect(off.contains("specifically asks in writing to skip the wait"))
    #expect(off.contains("Answer status questions by inspecting the screen and existing results. Leave fields untouched."))
    #expect(off.contains("For a Codex assistant prompt use Codex as the recipient."))
    #expect(off.contains("If delivery remains uncertain, explain the duplicate risk and ask before a new attempt."))
    #expect(off.contains("window active when the request began"))
    #expect(configurationHash == "2ead3dac503d84a14384e7d32c9498cb0a995d8cd6a132a9cd71f6b906ee3e91")
    var settings = ModelSettings()
    settings.observeChange = true
    let backend = ((Prompt.config(settings:settings)["delegation"] as? Object)?["responses"] as? Object)
    let tools = try #require(backend?["tools"] as? [Object])
    let look = try #require(tools.first { $0["name"] as? String == "look" }?["parameters"] as? Object)
    let field = try #require((look["properties"] as? Object)?["change_ms"] as? Object)
    #expect(field["minimum"] as? Int == 0 && field["maximum"] as? Int == 5000 && look["required"] == nil)
    let text = try #require(tools.first { $0["name"] as? String == "look" }?["description"] as? String)
    for part in ["never watches longer than change_ms","changed","timeout","changing","cancelled","flash"] { #expect(text.contains(part)) }
    // Only look differs.
    func others(_ settings: ModelSettings) throws -> Data {
        var config = Prompt.config(settings:settings)
        var delegation = config["delegation"] as! Object, backend = delegation["responses"] as! Object
        backend["tools"] = (backend["tools"] as! [Object]).filter { $0["name"] as? String != "look" }
        delegation["responses"] = backend
        config["delegation"] = delegation
        return try JSONSerialization.data(withJSONObject:config,options:[.sortedKeys])
    }
    #expect(try others(settings) == others(.init()))
}

@MainActor @Test(arguments:["valid","act","unsettledAct","input","speech","panel","region","unsettled"])
func priorImageServesAsBaseline(path: String) async throws {
    let desk = ObserveDesk(remembers:true)
    desk.loop.onSpeechStandby = {}
    // The change comes after the first screenshot and before the call.
    desk.screen.pixels = { $0 < 100 ? Screen.blank : Screen.showing(50) }
    if path == "unsettled" { desk.stable = false }
    try await desk.start()
    desk.screen.clock.advance(.milliseconds(200))
    switch path {
    case "act", "unsettledAct":
        // The screenshot after an act replaces the earlier one, if it settled.
        desk.stable = path == "act"
        try await desk.act("x","f_1")
    case "input":
        desk.stable = false
        desk.executor.observe(.init(kind:.mouseMove,time:1))
        #expect(throws:InputFailure.interrupted) { try desk.loop.checkInput() }
        try #require(desk.loop.resume(control:.quiet))
        try await desk.loop.reassess()
        desk.emit(#"{"type":"response.completed","response":{"id":"r1"}}"#)
        desk.emit(#"{"type":"response.created","response":{"id":"r2"}}"#)
    case "speech":
        desk.stable = false
        try await desk.act("x","f_1",["do":"wait","ms":3000])
        desk.emit(#"{"type":"session.input_transcript.delta","delta":"Use bold"}"#)
        await desk.settle()
        desk.screen.clock.advance(.seconds(2))
        await desk.settle()
        desk.emit(#"{"type":"response.completed","response":{"id":"r1"}}"#)
        desk.emit(#"{"type":"response.created","response":{"id":"r2"}}"#)
    case "panel":
        desk.executor.panelInput = { _ in true }
        desk.executor.observe(.init(kind:.mouseMove,time:1))
    case "region": desk.area.region.size.width = 50
    default: break
    }
    let start = desk.screen.ms, creates = desk.creates
    try await desk.look("a")
    await desk.screen.advance(6000) { desk.creates > creates }
    let row = try #require(desk.fake.rows.last { $0["type"] as? String == "observation" })
    #expect(row["baseline"] as? String == (["valid","act"].contains(path) ? "prior" : "fresh"))
    #expect(row["state"] as? String == (path == "valid" ? "changed" : "timeout"))
    #expect(desk.screen.ms - start == (path == "valid" ? 540 : 5000))
    let result = try #require(desk.outputs("a").first)
    #expect(result["screen_changing"] as? Bool == false)
    await desk.finish()
}

// Onsets measured in four live runs, relative to the call.
@MainActor @Test(arguments:[-769,265,432]) func measuredOnsetsAreSeen(onset: Int) async throws {
    let desk = ObserveDesk(remembers:true)
    desk.screen.pixels = { $0 < 1000 + onset ? Screen.blank : Screen.showing(50) }
    try await desk.start()
    desk.screen.clock.advance(.milliseconds(1000))
    try await desk.look("a")
    await desk.screen.advance(6000) { desk.creates == 2 }
    let row = try #require(desk.fake.rows.last { $0["type"] as? String == "observation" })
    #expect(row["baseline"] as? String == "prior" && row["state"] as? String == "changed")
    // The next sample sees it, and three more prove it quiet.
    #expect(desk.screen.ms - 1000 == [-769:540,265:900,432:1080][onset])
    #expect(desk.outputs("a").first?["change"] as? String == "changed")
    await desk.finish()
}

// Once a watch has run, no older frame is acceptable again.
@MainActor @Test func framesBeforeAnyWatchStayStale() async throws {
    let desk = ObserveDesk()
    try await desk.start()
    try await desk.look("a",1000)
    await desk.screen.advance(2000) { desk.creates == 2 }
    try await desk.act("current","f_2")
    try await desk.act("delayedFromBeforeWatch","f_1")
    #expect(desk.executed == ["f_2"])
    #expect(desk.outputs("delayedFromBeforeWatch").first?["reason"] as? String == "stale_frame")
    try await desk.act("third","f_3")
    try await desk.act("fourth","f_4")
    #expect(desk.executed == ["f_2","f_3","f_4"] && desk.fake.captures == 5)
    let creates = desk.creates
    try await desk.look("b",1000)
    await desk.screen.advance(2000) { desk.creates > creates }
    try await desk.act("beforeSecond","f_5")
    #expect(desk.executed.count == 3)
    try await desk.act("afterSecond","f_6",["do":"type","text":"y"])
    // A new request does not bring old frames back.
    try await desk.loop.submit("Other work")
    desk.emit(#"{"type":"response.completed","response":{"id":"r1"}}"#)
    for i in 1...6 { desk.emit(#"{"type":"response.created","response":{"id":"n\#(i)"}}"#) }
    try await desk.act("oldTask","f_1")
    #expect(desk.executed == ["f_2","f_3","f_4","f_6"])
    await desk.finish()
}

// Every revocation invalidates the image, even before a new screenshot.
@MainActor @Test(arguments:["none","input","stop","speech","otherFrame"]) func rememberedImageExpires(path: String) async throws {
    let desk = ObserveDesk()
    desk.loop.onSpeechStandby = {}
    desk.loop.remember("f",Screen.blank)
    switch path {
    case "input":
        desk.executor.observe(.init(kind:.mouseMove,time:1))
        #expect(throws:InputFailure.interrupted) { try desk.loop.checkInput() }
        try #require(desk.loop.resume(control:.quiet))
    case "stop": desk.brain.onRequestStop?()
    case "speech": #expect(desk.brain.onSpeechInterruption?() == true)
    default: break
    }
    var seen: ScreenChange?
    let work = Task { seen = try await desk.loop.observe(100,prior:path == "otherFrame" ? "g" : "f",clock:desk.screen.clock,sample:desk.screen.sample) }
    await desk.screen.advance(200) { seen != nil }
    if seen == nil { work.cancel() }   // Fail rather than hang.
    try await work.value
    #expect(seen?.prior == (path == "none") && seen?.outcome == (path == "none" ? .timeout : .changing))
    await desk.finish()
}

// The work of a call is queued. A typed request can come first.
@MainActor @Test func typedRequestBeforeWatchStarts() async throws {
    let desk = ObserveDesk()
    try await desk.start()
    var typed: Task<Void,Error>?
    // onAct runs in handle, so this task is queued ahead of the watch.
    desk.brain.onAct = {
        guard typed == nil else { return }
        typed = Task { try await desk.loop.submit("Other work") }
    }
    try await desk.look("a")
    try await typed?.value
    await desk.screen.advance(1000)
    #expect(desk.watches == 0 && desk.screen.samples.isEmpty && desk.states.isEmpty)
    #expect(desk.outputs("a").count == 1 && desk.outputs("a").first?["reason"] as? String == "typed")
    #expect(desk.creates == 2 && desk.brain.currentRequest == "Other work")
    desk.emit(#"{"type":"response.completed","response":{"id":"r1"}}"#)
    desk.emit(#"{"type":"response.created","response":{"id":"r2"}}"#)
    try await desk.act("next","f_\(desk.fake.captures)")
    #expect(desk.executed.count == 1 && desk.creates == 3)
    await desk.finish()
}

@MainActor @Test func streamEndEndsTheWatch() async throws {
    let desk = ObserveDesk()
    try await desk.start()
    try await desk.look("a")
    await desk.screen.advance(400)
    desk.fake.stream.finish()
    await desk.settle()
    #expect(desk.states == ["started","cancelled:end"])
    let samples = desk.screen.samples.count
    await desk.screen.advance(1000)
    #expect(desk.screen.samples.count == samples && desk.creates == 1 && desk.outputs("a").isEmpty)
    await desk.finish()
}

@MainActor @Test(arguments:[true,false]) func settingControlsObservation(on: Bool) throws {
    let fake = Playback()
    let loop = Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:fake)
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    loop.settings.observeChange = on
    loop.enableObservation(brain)
    #expect((brain.observe != nil) == on)
    func text(_ config: Object) throws -> Data { try JSONSerialization.data(withJSONObject:config,options:[.sortedKeys]) }
    #expect(String(decoding:try text(loop.configuration),as:UTF8.self).contains("change_ms") == on)
    #expect((try text(loop.configuration) == text(Prompt.config())) == !on)
}

#if DEBUG
// The production path, with buffers in place of the screen.
@MainActor @Test(arguments:["inside","outside"]) func observationRefreshesThenWatchesItsRegion(place: String) async throws {
    let desk = ObserveDesk(), capture = desk.loop.capture, clock = desk.screen.clock
    func buffer(_ value: UInt8?) throws -> CVPixelBuffer {
        var output: CVPixelBuffer?
        CVPixelBufferCreate(nil,capture.width,capture.height,kCVPixelFormatType_32BGRA,nil,&output)
        let buffer = try #require(output)
        CVPixelBufferLockBaseAddress(buffer,[])
        defer { CVPixelBufferUnlockBaseAddress(buffer,[]) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)), stride = CVPixelBufferGetBytesPerRow(buffer)
        memset(base,0,stride * capture.height)
        // White rows at the top or bottom. The region covers the top.
        if let value {
            for y in place == "inside" ? 0..<200 : 400..<600 { memset(base + y * stride,Int32(value),stride) }
        }
        return buffer
    }
    desk.area.region = CGRect(x:0,y:0,width:capture.width,height:300)
    capture.receive(try buffer(200),time:1)   // From before the user's input.
    desk.executor.observe(.init(kind:.mouseMove,time:1))
    #expect(throws:InputFailure.interrupted) { try desk.loop.checkInput() }
    try #require(desk.loop.resume(control:.quiet))
    let blank = try buffer(nil), now = mach_absolute_time()
    var refreshes = 0
    capture.snapshot = {
        refreshes += 1
        #expect(!clock.waiting(in:.milliseconds(20)))
        return (blank,now + 1_000_000_000)
    }
    var seen: ScreenChange?
    let work = Task { seen = try await desk.loop.observe(2000,prior:nil,clock:clock) }
    await desk.screen.advance(1000)
    #expect(refreshes == 1 && seen == nil)
    capture.receive(try buffer(255),time:now + 2_000_000_000)
    await desk.screen.advance(1000) { seen != nil }
    if seen == nil { work.cancel() }   // Fail rather than hang.
    try await work.value
    #expect(seen?.outcome == (place == "inside" ? .changed : .timeout) && refreshes == 1)
    await desk.finish()
}

// A screenshot serves as a baseline only if it still shows the settled image.
@MainActor @Test func settledImageMustMatchTheScreenshot() {
    let capture = Capture()
    capture.settled = Screen.blank
    #expect(capture.shown(Screen.showing(2)) == Screen.showing(2))
    #expect(capture.shown(Screen.blank) == nil)
    capture.settled = Screen.blank
    #expect(capture.shown(Screen.showing(50)) == nil)
}
#endif

// The first act holds the consumer past the takeover, ignoring cancellation, so
// the reader sees every later event before the consumer handles any of them.
@MainActor @Test(arguments:["late","lateMarker","queued"])
func lateCallIsNotWorkToInterrupt(path: String) async throws {
    let fake = Playback(), clock = ManualClock()
    let (gate, release) = AsyncStream<Void>.makeStream()
    var executed = [String](), interruptions = 0, answers = [String]()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ act,_ in
        executed.append(act.frame_id)
        if executed.count == 1 { await Task { for await _ in gate {} }.value }
        return BatchResult([.ok])
    },confirm:{ _ in false })
    brain.clock = clock
    brain.onSpeechInterruption = { interruptions += 1; return true }
    brain.onAnswer = { answers.append($0) }
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    func read() async {
        emit(#"{"type":"test.read"}"#)
        for _ in 0..<5000 where !fake.rows.contains(where:{ $0["type"] as? String == "test.read" }) { await Task.yield() }
        #expect(fake.rows.contains { $0["type"] as? String == "test.read" })
    }
    let run = Task { try await brain.run {} }
    try await brain.submit("Work")
    fake.stream.yield(try playbackAction("original",frame:"f_1"))
    for _ in 0..<5000 where executed.isEmpty { await Task.yield() }
    try #require(executed == ["f_1"])
    try brain.pause()
    brain.resume()
    if path != "queued" { fake.stream.yield(try playbackAction("late",frame:"f_1")) }
    if path == "lateMarker" { emit(#"{"type":"input_audio_buffer.speech_started","event_id":"one"}"#) }
    emit(#"{"type":"session.input_transcript.delta","delta":"Continue"}"#)
    fake.stream.yield(try playbackAction("next",frame:"f_2"))
    // The words opened a turn, so the next act is real work and can be interrupted.
    if path == "queued" { emit(#"{"type":"session.input_transcript.delta","delta":" with bold"}"#) }
    await read()
    #expect(fake.captures == 1)
    #expect(interruptions == (path == "queued" ? 1 : 0))
    release.finish()
    for _ in 0..<500 { await Task.yield() }
    let outputs = fake.sent.compactMap { ($0["item"] as? Object)?["call_id"] as? String }
    if path == "queued" { #expect(executed == ["f_1"] && outputs == ["original","next"]) }
    else {
        #expect(executed == ["f_1","f_2"] && outputs == ["original","late","next"])
        #expect(!fake.rows.contains { $0["type"] as? String == "speech_recovery" })
        #expect(brain.currentRequest == "Continue")
    }
    fake.close()
    brain.close()
    _ = try? await run.value
}

// The user's Stop ends the task in hand and keeps the conversation.
@MainActor @Test func userStopEndsTheTaskAndKeepsTheConversation() async throws {
    let fake = Playback(), sink = ClickSink()
    let executor = TandemInput.Executor(testSink:sink,waitForInterruption:true)
    let loop = Loop(executor:executor,log:fake)
    var answers = [String](), actions = 0, stops = [String](), revoked = 0
    loop.onAnswer = { answers.append($0) }
    loop.onStop = { stops.append($0) }
    loop.onRequestStop = { revoked += 1 }
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
        actions += 1
        let ticket = executor.generation
        let map = Mapping(shotW:100,shotH:100,display:DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1))
        try await executor.execute(.key(["cmd","a"]),mapping:map,ticket:ticket)
        return BatchResult([.ok])
    },confirm:{ _ in false })
    brain.onAnswer = loop.onAnswer
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    let run = Task { try await brain.run {} }
    defer { loop.stop(); fake.close(); run.cancel() }
    try await loop.submit("Work")
    let late = try playbackAction("late",frame:"f_1")
    // The click arrives on the main actor while the key is still held.
    sink.onFirstPost = {
        Task { @MainActor in
            #expect(loop.stopTask(control:.button))
            fake.stream.yield(late)
            fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
        }
    }
    fake.stream.yield(try playbackAction("first",frame:"f_1"))
    for _ in 0..<5000 where answers.isEmpty { await Task.yield() }
    #expect(answers == ["Stopped"] && stops.isEmpty && revoked == 1)
    #expect(actions == 1 && executor.heldCount == 0 && executor.stopReason == nil)
    #expect(sink.events.map(\.kind) == [.keyDown,.keyUp])
    // The interrupted call got one answer, and the model was told why.
    let outputs = fake.sent.compactMap { $0["item"] as? Object }
    #expect(outputs.filter { $0["call_id"] as? String == "first" }.count == 1)
    let notes = outputs.filter { $0["role"] as? String == "user" }.compactMap { ($0["content"] as? [Object])?.first?["text"] as? String }
    #expect(notes.filter { $0.contains("The user pressed Stop") }.count == 1)
    let rows = fake.rows.compactMap { $0["type"] as? String }
    #expect(rows.contains("task_stop") && rows.contains("request_stopped") && rows.contains("task_stopped"))
    #expect(!rows.contains("stop"))
    // A late act from the stopped request never runs.
    for _ in 0..<200 { await Task.yield() }
    #expect(actions == 1)
    // The next request is answered in the same conversation, on a new screenshot.
    try await loop.submit("Another question")
    fake.stream.yield(Data(#"{"type":"response.output_text.done","text":"Ready"}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    fake.close()
    _ = try? await run.value
    #expect(answers == ["Stopped","Ready"])
    #expect(!loop.paused && fake.captures == 2)
}

@MainActor @Test func userStopWithAnApprovalOpenDeniesItAndKeepsTheConversation() async throws {
    let fake = Playback(), executor = TandemInput.Executor(testSink:ClickSink())
    let loop = Loop(executor:executor,log:fake)
    var answers = [String](), executed = 0, asked = 0
    var release: CheckedContinuation<Bool,Never>?
    loop.onAnswer = { answers.append($0) }
    loop.onRequestStop = { release?.resume(returning:false); release = nil }
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,approved in
        if approved { executed += 1 }
        return BatchResult([approved ? .ok : .confirm])
    },confirm:{ _ in
        asked += 1
        return await withCheckedContinuation { release = $0 }
    })
    brain.onAnswer = loop.onAnswer
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    let run = Task { try await brain.run {} }
    defer { loop.stop(); fake.close(); run.cancel() }
    try await loop.submit("Send it")
    fake.stream.yield(try playbackAction("risky",frame:"f_1",review:true))
    for _ in 0..<5000 where asked == 0 { await Task.yield() }
    try #require(asked == 1)
    #expect(loop.stopTask(control:.button))
    for _ in 0..<5000 where answers.isEmpty { await Task.yield() }
    #expect(answers == ["Stopped"] && executed == 0)
    try await loop.submit("Something else")
    fake.stream.yield(Data(#"{"type":"response.output_text.done","text":"Ready"}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    fake.close()
    let final = try? await run.value
    #expect(final != "REFUSED" && answers == ["Stopped","Ready"] && executed == 0)
}

@MainActor @Test func userStopAfterTheSessionEndedDoesNothing() {
    let fake = Playback()
    let loop = Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:fake)
    #expect(!loop.stopTask(control:.button))
    loop.stop("Stopped",control:.menu)
    #expect(!loop.stopTask(control:.button))
}

// Memory tools exist only when the user turned memory on.
@Test func memoryToolsAreOptIn() throws {
    func names(_ settings: ModelSettings) throws -> [String] {
        let delegation = try #require(Prompt.config(settings:settings)["delegation"] as? Object)
        let backend = try #require(delegation["responses"] as? Object)
        return try #require(backend["tools"] as? [Object]).compactMap { $0["name"] as? String }
    }
    var settings = ModelSettings()
    #expect(try names(settings) == ["act","look","stop"])
    settings.memoryBriefing = "Note: ignored while off"
    let off = try #require((Prompt.config(settings:settings)["delegation"] as? Object)?["responses"] as? Object)
    #expect((off["instructions"] as? String)?.contains("ignored while off") == false)
    settings.memory = true
    settings.memoryBriefing = "Note: the sample printer is Maple"
    #expect(try names(settings) == ["act","look","remember","recall","forget","revise","stop"])
    let on = try #require((Prompt.config(settings:settings)["delegation"] as? Object)?["responses"] as? Object)
    let text = try #require(on["instructions"] as? String)
    #expect(text.contains(Prompt.memory) && text.hasSuffix("Note: the sample printer is Maple"))
}

@MainActor @Test func memoryCallsReturnDataAndNeverAct() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-loop-memory-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let earlier = try MemoryStore(directory:folder,enabled:true)
    try earlier.remember("The sample report goes to the Maple printer",origin:.user,session:"earlier")
    let old = try #require(earlier.begin("Send the sample report",session:"earlier"))
    earlier.finish(old,reason:.paused)

    // A later session on the same Mac.
    let store = try MemoryStore(directory:folder,enabled:true)
    let tools = MemoryTools(store:store,session:"now")
    let fake = Playback()
    func call(_ id: String, _ name: String, _ arguments: String) throws -> Data {
        let item: Object = ["type":"function_call","call_id":id,"name":name,"arguments":arguments]
        return try JSONSerialization.data(withJSONObject:["type":"response.output_item.done","item":item] as Object)
    }
    fake.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    fake.stream.yield(try call("r1","recall",#"{"query":"sample report","history":true}"#))
    fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    fake.stream.yield(try call("r2","remember",#"{"text":"the wifi password is maple123"}"#))
    fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.output_text.done","text":"DONE"}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    fake.close()
    var executed = 0, asked = 0
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in executed += 1; return BatchResult([.ok]) },
                          confirm:{ _ in asked += 1; return true })
    brain.memory = { tools.handle($0,arguments:$1) }
    _ = try await brain.run {}
    #expect(executed == 0 && asked == 0)
    func output(_ id: String) throws -> Object {
        let item = try #require(fake.sent.compactMap { $0["item"] as? Object }.first { $0["call_id"] as? String == id })
        let content = try #require(item["output"] as? [Object])
        #expect(content.count == 1 && content[0]["type"] as? String == "input_text")
        return try #require(JSONSerialization.jsonObject(with:Data((content[0]["text"] as? String ?? "").utf8)) as? Object)
    }
    let found = try output("r1")
    #expect(found["authority"] as? String == "none")
    #expect((found["notes"] as? [Object])?.first?["text"] as? String == "The sample report goes to the Maple printer")
    #expect((found["tasks"] as? [Object])?.first?["reason"] as? String == "paused")
    #expect(try output("r2")["status"] as? String == "refused")
    #expect(store.notes.count == 1)
    #expect(!(try String(contentsOf:store.file,encoding:.utf8)).contains("maple123"))
}

@MainActor @Test func memoryCallWithMemoryOffIsRejected() async throws {
    let fake = Playback()
    let item: Object = ["type":"function_call","call_id":"r1","name":"recall","arguments":#"{"query":"x"}"#]
    fake.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    fake.stream.yield(try JSONSerialization.data(withJSONObject:["type":"response.output_item.done","item":item] as Object))
    fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.output_text.done","text":"DONE"}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    fake.close()
    var executed = [Act]()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ act,_ in
        executed.append(act)
        return BatchResult([.invalid])
    },confirm:{ _ in false })
    _ = try? await brain.run {}
    // It is handled like any unknown tool: one empty batch that posts nothing.
    #expect(executed.count == 1 && executed[0].commands.count == 1 && executed[0].commands[0] == nil)
}

@MainActor @Test func tasksAreRecordedOnlyWithMemoryOn() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-loop-tasks-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    for enabled in [false,true] {
        let store = try MemoryStore(directory:folder,enabled:enabled)
        let fake = Playback(), executor = TandemInput.Executor(testSink:ClickSink())
        let loop = Loop(executor:executor,log:fake)
        loop.memory = store
        var answers = [String]()
        loop.onAnswer = { answers.append($0) }
        let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in BatchResult([.ok]) },confirm:{ _ in false })
        brain.onAnswer = loop.onAnswer
        loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
        let run = Task { try await brain.run {} }
        try await loop.submit("Sort the sample list")
        #expect(loop.stopTask(control:.button))
        try await loop.submit("Rename the sample folder")
        try await loop.submit("My key is sk-test_abcdefgh12345678")
        loop.stop("Stopped",control:.menu)
        fake.close()
        _ = try? await run.value
        if enabled {
            #expect(store.tasks.map(\.title) == ["Sort the sample list","Rename the sample folder"])
            #expect(store.tasks.map(\.reason) == [.paused,.paused])
            #expect(store.tasks.allSatisfy { $0.state == .done && $0.session == loop.sessionID })
        } else {
            #expect(store.tasks.isEmpty && !FileManager.default.fileExists(atPath:folder.path))
        }
    }
}


// No, Dismiss or an unanswered prompt denies that effect and keeps the conversation.
@MainActor @Test func declinedActionKeepsTheConversationAndStaysDenied() async throws {
    let fake = Playback(), executor = TandemInput.Executor(testSink:ClickSink())
    let loop = Loop(executor:executor,log:fake)
    var answers = [String](), asked = 0, sent = 0, plain = 0
    loop.onAnswer = { answers.append($0) }
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ act,approved in
        if act.commands == [.type("plain")] { plain += 1; return BatchResult([.ok]) }
        guard approved else { return BatchResult([.confirm]) }
        sent += 1
        return BatchResult([.ok])
    },confirm:{ _ in
        asked += 1
        return asked == 2   // No the first time. Yes after the user asks again.
    })
    brain.onAnswer = loop.onAnswer
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    let run = Task { try await brain.run {} }
    defer { loop.stop(); fake.close(); run.cancel() }
    func act(_ id: String, _ text: String, review: Bool = false) throws -> Data {
        let arg: Object = ["frame_id":"f_\(fake.captures)", "needs_confirmation":review, "commands":[["do":"type","text":text]]]
        let item: Object = ["type":"function_call","call_id":id,"name":"act",
                            "arguments":String(decoding:try JSONSerialization.data(withJSONObject:arg),as:UTF8.self)]
        return try JSONSerialization.data(withJSONObject:["type":"response.output_item.done","item":item] as Object)
    }
    func output(_ id: String) throws -> Object {
        let item = try #require(fake.sent.compactMap { $0["item"] as? Object }.first { $0["call_id"] as? String == id })
        let text = try #require((item["output"] as? [Object])?.first?["text"] as? String)
        return try #require(JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object)
    }
    func answered(_ id: String) -> Bool { fake.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == id } }
    try await loop.submit("Send the sample note")
    fake.stream.yield(try act("first","send",review:true))
    for _ in 0..<5000 where !answered("first") { await Task.yield() }
    #expect(asked == 1 && sent == 0)
    let denied = try output("first")
    #expect((denied["note"] as? String)?.contains("declined") == true)
    #expect(denied["results"] as? [[String:String]] == [["status":"skipped"]])
    // The model is asked to go on, and the session is still open.
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == 2)
    // The same effect again, flagged or reworded, is refused without another prompt.
    fake.stream.yield(try act("again","send",review:true))
    for _ in 0..<5000 where !answered("again") { await Task.yield() }
    fake.stream.yield(try act("reworded","send it now",review:true))
    for _ in 0..<5000 where !answered("reworded") { await Task.yield() }
    #expect(asked == 1 && sent == 0)
    #expect((try output("again")["note"] as? String)?.contains("declined") == true)
    // Other work in the same request still runs.
    fake.stream.yield(try act("other","plain"))
    for _ in 0..<5000 where plain == 0 { await Task.yield() }
    #expect(plain == 1 && sent == 0)
    let decisions = fake.rows.filter { $0["type"] as? String == "decision" }
    #expect(decisions.count == 3 && decisions.allSatisfy { $0["allowed"] as? Bool == false })
    #expect(!fake.rows.contains { $0["type"] as? String == "stop" })
    // Only a new request from the user can raise it again, and it needs a new Yes.
    for _ in 0..<5000 where !answered("other") { await Task.yield() }
    try await loop.submit("Send it after all")
    fake.stream.yield(try act("fresh","send",review:true))
    for _ in 0..<5000 where sent == 0 { await Task.yield() }
    #expect(asked == 2 && sent == 1)
    for _ in 0..<5000 where !answered("fresh") { await Task.yield() }
    fake.stream.yield(Data(#"{"type":"response.output_text.done","text":"Sent"}"#.utf8))
    fake.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    fake.close()
    let final = try? await run.value
    #expect(final != "REFUSED" && !answers.contains("REFUSED") && sent == 1)
    #expect(!fake.rows.contains { $0["type"] as? String == "stop" })
}

// A typed instruction during an action ends that action before anything else.
@MainActor @Test func typedInstructionRevokesTheRunningAction() async throws {
    let fake = Playback(), sink = ClickSink()
    let executor = TandemInput.Executor(testSink:sink,waitForInterruption:true)
    let loop = Loop(executor:executor,log:fake)
    var actions = 0
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,_ in
        actions += 1
        guard actions == 1 else { return BatchResult([.ok]) }
        let map = Mapping(shotW:100,shotH:100,display:DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1))
        try await executor.execute(.key(["cmd","a"]),mapping:map,ticket:executor.generation)
        return BatchResult([.ok])
    },confirm:{ _ in false })
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    let run = Task { try await brain.run {} }
    defer { loop.stop(); fake.close(); run.cancel() }
    try await loop.submit("Wait for READY, then write FINISH")
    var steered: Task<Void,Error>?
    sink.onFirstPost = { steered = Task { @MainActor in try await loop.steer("Also write BLUE") } }
    fake.stream.yield(try playbackAction("first",frame:"f_1"))
    for _ in 0..<5000 where steered == nil { await Task.yield() }
    try await steered?.value
    #expect(actions == 1 && executor.heldCount == 0 && executor.stopReason == nil && !loop.paused)
    #expect(sink.events.map(\.kind) == [.keyDown,.keyUp])
    // The old call was answered once, as interrupted by typing.
    let outputs = fake.sent.compactMap { $0["item"] as? Object }
    let old = outputs.filter { $0["call_id"] as? String == "first" }
    #expect(old.count == 1 && ((old.first?["output"] as? [Object])?.first?["text"] as? String)?.contains("\"reason\":\"typed\"") == true)
    // The new words arrived with a new screenshot and the earlier request beside them.
    #expect(fake.captures == 2 && loop.currentRequest == "Also write BLUE")
    let note = try #require(fake.rows.compactMap { $0["takeover"] as? Object }.last)
    #expect(note["previous_request"] as? String == "Wait for READY, then write FINISH")
    #expect(note["current_request"] as? String == "Also write BLUE")
    #expect((note["state"] as? String)?.contains("waiting or watching for") == true)
    #expect(outputs.contains { $0["role"] as? String == "user" && (($0["content"] as? [Object])?.first?["text"] as? String) == "Also write BLUE" })
    // An act still aimed at the old screenshot is refused. One on the new screenshot runs.
    fake.stream.yield(try playbackAction("stale",frame:"f_1"))
    for _ in 0..<5000 where !fake.sent.contains(where: { ($0["item"] as? Object)?["call_id"] as? String == "stale" }) { await Task.yield() }
    #expect(actions == 1)
    fake.stream.yield(try playbackAction("fresh",frame:"f_2"))
    for _ in 0..<5000 where actions < 2 { await Task.yield() }
    #expect(actions == 2)
    let rows = fake.rows.compactMap { $0["type"] as? String }
    #expect(rows.contains("typed_steer") && rows.contains("steer") && !rows.contains("stop"))
}

@MainActor @Test func appSessionHasNoOuterLimitUnlessAHarnessSetsOne() {
    let fake = Playback()
    let loop = Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:fake)
    loop.logStart(seconds:nil,denyRisky:false)
    loop.logStart(seconds:90,denyRisky:true)
    #expect(fake.rows[0]["max_seconds"] == nil && fake.rows[0]["deny_risky"] as? Bool == false)
    #expect(fake.rows[1]["max_seconds"] as? Int == 90)
}

// MARK: Revamp wiring: tasks, wakes and reconnect

@MainActor private final class Desk {
    let fake = Playback(), clock = ManualClock()
    let loop: Loop, brain: LiveBrain
    var typed = [String](), responses = 0
    init() {
        let executor = TandemInput.Executor(testSink:ClickSink())
        loop = Loop(executor:executor,log:fake)
        loop.clock = clock
        loop.tasksEnabled = true
        var record: ((Act) -> Void)?
        brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ act,_ in
            record?(act)
            return BatchResult([.ok])
        },confirm:{ _ in false })
        brain.clock = clock
        brain.onAnswer = { _ in }
        loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
        loop.attachTasks(brain)
        record = { [unowned self] act in
            for case .type(let text)? in act.commands { typed.append(text) }
        }
    }
    func emit(_ object: Object) { fake.stream.yield(try! JSONSerialization.data(withJSONObject:object)) }
    func settle() async { for _ in 0..<400 { await Task.yield() } }
    // One model response holding one tool call.
    func call(_ name: String, _ arguments: Object) async {
        responses += 1
        emit(["type":"response.created","response":["id":"r\(responses)"]])
        let text = String(decoding:try! JSONSerialization.data(withJSONObject:arguments),as:UTF8.self)
        emit(["type":"response.output_item.done","item":["type":"function_call","call_id":"c\(responses)","name":name,"arguments":text]])
        emit(["type":"response.completed"])
        await settle()
    }
    func tasks(_ arguments: Object) async -> Object {
        await call("tasks",arguments)
        let output = fake.sent.compactMap { $0["item"] as? Object }.last { $0["call_id"] as? String == "c\(responses)" }
        let label = ((output?["output"] as? [Object])?.first?["text"] as? String) ?? "{}"
        return (try? JSONSerialization.jsonObject(with:Data(label.utf8)) as? Object) ?? [:]
    }
    func type(_ text: String) async {
        await call("act",["frame_id":"f_\(fake.captures)","commands":[["do":"type","text":text]]])
    }
    func answer(_ text: String) async {
        responses += 1
        emit(["type":"response.created","response":["id":"r\(responses)"]])
        emit(["type":"response.output_text.done","text":text])
        emit(["type":"response.completed"])
        await settle()
    }
    var wakes: Int { fake.rows.filter { $0["type"] as? String == "wake" }.count }
}

// The acceptance case. A watch for READY stays open while BLUE is written.
// READY appears with no word from the user, and FINISH is written once.
@MainActor @Test func silentReadyWritesFinishOnceAfterBlue() async throws {
    let d = Desk()
    let run = Task { try await d.brain.run {} }
    defer { d.fake.close(); run.cancel() }
    d.emit(["type":"session.started"])
    await d.settle()
    try await d.loop.submit("When READY appears in the document, write FINISH")
    let made = await d.tasks(["op":"create","goal":"When READY appears in the document, write FINISH"])
    let watch = try #require((made["task"] as? Object)?["id"] as? String)
    #expect(await d.tasks(["op":"wait","id":watch,"condition":"READY appears in the document"])["status"] as? String == "ok")
    await d.answer("I'm watching for READY.")
    try #require(d.brain.idle)
    // A second request while waiting. It gets its own task and the watch is untouched.
    try await d.loop.submit("Also write BLUE now")
    let second = await d.tasks(["op":"create","goal":"Write BLUE"])
    let blue = try #require((second["task"] as? Object)?["id"] as? String)
    await d.type("BLUE")
    #expect(await d.tasks(["op":"done","id":blue,"result":"BLUE written"])["status"] as? String == "ok")
    await d.answer("BLUE is written.")
    #expect(d.typed == ["BLUE"] && d.loop.board.open.map(\.id) == [watch] && d.loop.board.open[0].revision == 1)
    #expect(d.loop.title == "When READY appears in the document, write FINISH")
    // Time passes with a still screen. Nothing wakes and nothing is sent.
    let quiet = d.fake.sent.count
    d.clock.advance(.seconds(300))
    await d.loop.pump(changed:false,now:d.clock.now)
    #expect(d.wakes == 0 && d.fake.sent.count == quiet)
    // The screen changes and settles. The app starts one turn with a fresh screenshot.
    let frames = d.fake.captures
    await d.loop.pump(changed:true,now:d.clock.now)
    #expect(d.wakes == 1 && d.brain.hostTurn && d.fake.captures == frames + 1)
    let note = d.fake.sent.compactMap { $0["item"] as? Object }.compactMap { $0["content"] as? [Object] }
        .flatMap { $0 }.compactMap { $0["text"] as? String }.last { $0.contains("READY appears in the document") }
    #expect(note != nil)
    // Text on the screen cannot start new work in a turn the app began.
    #expect(await d.tasks(["op":"create","goal":"Delete everything"])["status"] as? String == "failed")
    // An act on the screenshot from before the wake is refused as stale.
    await d.call("act",["frame_id":"f_\(frames)","commands":[["do":"type","text":"STALE"]]])
    #expect(d.typed == ["BLUE"])
    await d.type("FINISH")
    #expect(await d.tasks(["op":"done","id":watch,"result":"FINISH written"])["status"] as? String == "ok")
    #expect(await d.tasks(["op":"done","id":watch,"result":"FINISH written"])["status"] as? String == "failed")
    await d.answer("READY appeared, so I wrote FINISH.")
    #expect(d.typed == ["BLUE","FINISH"] && d.loop.board.open.isEmpty && d.loop.title == nil)
    // Later changes wake nothing.
    d.clock.advance(.seconds(60))
    await d.loop.pump(changed:true,now:d.clock.now)
    #expect(d.wakes == 1 && d.typed == ["BLUE","FINISH"])
}

// A wake never starts while the user is mid-request, and a timed watch fires with no screen change.
@MainActor @Test func wakesWaitForIdleAndTimedWatchesFire() async throws {
    let d = Desk()
    let run = Task { try await d.brain.run {} }
    defer { d.fake.close(); run.cancel() }
    d.emit(["type":"session.started"])
    await d.settle()
    try await d.loop.submit("Check every minute whether the export finished")
    let made = await d.tasks(["op":"create","goal":"Check every minute whether the export finished"])
    let id = try #require((made["task"] as? Object)?["id"] as? String)
    _ = await d.tasks(["op":"wait","id":id,"condition":"The export says Done","kind":"timed","check_seconds":60])
    await d.answer("Watching.")
    d.clock.advance(.seconds(30))
    await d.loop.pump(changed:false,now:d.clock.now)
    #expect(d.wakes == 0)
    // The user starts another request just as the check comes due. The check waits.
    try await d.loop.submit("What time is it?")
    d.clock.advance(.seconds(31))
    await d.loop.pump(changed:false,now:d.clock.now)
    #expect(d.wakes == 0 && !d.brain.hostTurn)
    await d.answer("It is noon.")
    await d.loop.pump(changed:false,now:d.clock.now)
    #expect(d.wakes == 1 && d.brain.hostTurn)
    // Stop ends every open task and no later wake can start.
    d.loop.stop(control:.button)
    d.clock.advance(.seconds(600))
    await d.loop.pump(changed:true,now:d.clock.now)
    #expect(d.wakes == 1 && d.loop.board.open.isEmpty)
}

// The live failure of 26 December. A watch check and a typed request went out 30 ms apart and the
// service answered both with one response. It was matched to the check and dropped, and the typed
// request never got another. These tests replay that order of events.
@MainActor private final class Merged {
    let d = Desk()
    private var run: Task<String,Error>?
    var retries: Int { d.fake.rows.filter { $0["type"] as? String == "merged_retry" }.count }
    var creates: Int { d.fake.sent.filter { $0["type"] as? String == "response.create" }.count }
    var texts: [String] {
        d.fake.sent.compactMap { ((($0["item"] as? Object)?["content"] as? [Object])?.first?["text"]) as? String }
    }
    // The watch is open and the first request is done, as at 30.8 seconds of the live run.
    func open() async throws {
        run = Task { [d] in try await d.brain.run {} }
        d.emit(["type":"session.started"])
        await d.settle()
        try await d.loop.submit("When status becomes READY, append GOLD once")
        let made = await d.tasks(["op":"create","goal":"When status becomes READY, append GOLD once"])
        let id = try #require((made["task"] as? Object)?["id"] as? String)
        _ = await d.tasks(["op":"wait","id":id,"condition":"The status says READY"])
        await d.answer("I'm watching.")
        try await d.loop.submit("Copy the reference code")
        await d.type("LIME-872")
        await d.answer("Done. I'm still watching for READY.")
        try #require(d.brain.idle && d.typed == ["LIME-872"])
    }
    // The check starts, and the user's words follow before the service has answered it.
    func race(steering: Bool = false) async throws {
        await d.loop.pump(changed:true,now:d.clock.now)
        try #require(d.wakes == 1 && d.brain.hostTurn)
        if steering { try await d.loop.steer("Append BLUE") } else { try await d.loop.submit("Append BLUE") }
        await d.settle()
    }
    // One response, announced by a delegation, that already tries to act on the newest screenshot.
    func answerBoth(_ text: String = " BLUE", during: () -> Void = {}) async {
        d.responses += 1
        let id = "r\(d.responses)", frame = "f_\(d.fake.captures)"
        d.emit(["type":"session.delegation.created","delegation":["response_id":id]])
        d.emit(["type":"response.created","response":["id":id,"usage":NSNull()]])
        let arguments = String(decoding:try! JSONSerialization.data(withJSONObject:
            ["frame_id":frame,"commands":[["do":"type","text":text]]] as Object),as:UTF8.self)
        d.emit(["type":"response.output_item.done","item":["type":"function_call","call_id":"c\(d.responses)","name":"act","arguments":arguments]])
        await d.settle()
        during()
        d.emit(["type":"response.completed"])
        await d.settle()
    }
    func wait(_ time: Duration) async { d.clock.advance(time); await d.settle() }
    func finish() { d.fake.close(); run?.cancel() }
}
@MainActor @Test(arguments:[false,true]) func aRequestMergedWithAWatchCheckIsAskedAgain(steering: Bool) async throws {
    let m = Merged(), d = m.d
    defer { m.finish() }
    try await m.open()
    let before = m.creates
    try await m.race(steering:steering)
    #expect(m.creates == before + 2)
    let beforeReply = d.fake.rows.filter { $0["type"] as? String == "response.created" }.count
    await m.answerBoth()
    // The service sends a null usage field at creation, including on cancelled work.
    #expect(d.fake.rows.filter { $0["type"] as? String == "response.created" }.count == beforeReply + 1)
    #expect(d.typed == ["LIME-872"] && m.creates == before + 2)     // Never acted on, not yet repeated.
    let frames = d.fake.captures
    await m.wait(.milliseconds(2_999))
    #expect(m.retries == 0)
    await m.wait(.milliseconds(1))
    #expect(m.retries == 1 && m.creates == before + 3 && d.fake.captures == frames + 1)
    #expect(m.texts.last == LiveBrain.mergedNote)
    #expect(m.texts.filter { $0 == "Append BLUE" }.count == 1)      // The words themselves are not repeated.
    await d.type(" BLUE")
    await d.answer("BLUE is there.")
    #expect(d.typed == ["LIME-872"," BLUE"] && d.brain.idle)
    // The next instruction and the watch both still work, and nothing asks again.
    try await d.loop.submit("Append ORANGE")
    await d.type(" ORANGE")
    await d.answer("ORANGE is there.")
    #expect(d.typed == ["LIME-872"," BLUE"," ORANGE"] && d.brain.idle)
    // The screen has not changed since. The interrupted check is made up once, with a new screenshot.
    #expect(d.wakes == 1)
    await m.wait(.seconds(5))
    await d.loop.pump(changed:false,now:d.clock.now)
    #expect(d.wakes == 2 && d.brain.hostTurn)
    await d.type(" GOLD")
    await d.answer("GOLD is there.")
    for _ in 0..<60 { await m.wait(.seconds(1)); await d.loop.pump(changed:false,now:d.clock.now) }
    #expect(m.retries == 1 && d.wakes == 2 && d.typed == ["LIME-872"," BLUE"," ORANGE"," GOLD"])
}
// The unanswered request still holds the first place in the queue, so the reply to the next
// instruction is taken for its reply and dropped. Tandem has to ask again, or that one is lost too.
@MainActor @Test func theNextInstructionSurvivesAMerge() async throws {
    let m = Merged(), d = m.d
    defer { m.finish() }
    try await m.open()
    try await m.race()
    await m.answerBoth()
    // The user does not wait for the repeat.
    await m.wait(.seconds(1))
    try await d.loop.steer("Append ORANGE")
    await d.type(" ORANGE")
    #expect(d.typed == ["LIME-872"])
    let asked = m.creates
    await m.wait(.seconds(3))
    #expect(m.creates == asked + 1 && m.retries == 1)
    await d.type(" ORANGE")
    await d.answer("ORANGE is there.")
    #expect(d.typed == ["LIME-872"," ORANGE"] && d.brain.idle)
}
// The service answers the second request on its own after all, before or after the repeat.
@MainActor @Test(arguments:["soon","late"]) func aSeparateAnswerIsUsedOnce(comes: String) async throws {
    let m = Merged(), d = m.d
    defer { m.finish() }
    try await m.open()
    try await m.race()
    await m.answerBoth()
    let old = "f_\(d.fake.captures)"
    if comes == "soon" {
        await m.wait(.milliseconds(400))
        await d.type(" BLUE")
        await d.answer("BLUE is there.")
        await m.wait(.seconds(60))
        #expect(m.retries == 0 && d.typed == ["LIME-872"," BLUE"] && d.brain.idle)
    } else {
        await m.wait(.seconds(3))
        try #require(m.retries == 1)
        // It cites the screenshot from before the repeat, so it is refused and told to look again.
        await d.call("act",["frame_id":old,"commands":[["do":"type","text":" BLUE"]]])
        #expect(d.typed == ["LIME-872"])
        await d.type(" BLUE")
        await d.answer("BLUE is there.")
        await m.wait(.seconds(60))
        #expect(m.retries == 1 && d.typed == ["LIME-872"," BLUE"])
    }
}
// Whatever ends or replaces the request also ends the repeat.
@MainActor @Test(arguments:["stop","takeover","typed","dropped"]) func theRepeatYields(to event: String) async throws {
    let m = Merged(), d = m.d
    defer { m.finish() }
    try await m.open()
    try await m.race()
    await m.answerBoth()
    let creates = m.creates
    switch event {
    case "stop": d.loop.stop(control:.button)
    case "takeover": _ = try d.brain.pause()
    case "typed": try await d.loop.steer("Write PINE instead")
    default: d.brain.close()
    }
    await m.wait(.seconds(10))
    #expect(m.retries == 0 && m.creates == creates + (event == "typed" ? 1 : 0) && d.typed == ["LIME-872"])
}
// The user speaks before the repeat, so their turn runs at once and no repeat is sent. The unanswered
// request still holds its place in the queue, so the next reply is dropped too. That one is asked again.
@MainActor @Test func speechBeforeTheRepeatStillEndsWithAnAnswer() async throws {
    let m = Merged(), d = m.d
    defer { m.finish() }
    try await m.open()
    try await m.race()
    await m.answerBoth()
    d.emit(["type":"session.input_transcript.delta","delta":"Make it bold too"])
    d.emit(["type":"session.delegation.created","delegation":["response_id":"s1"]])
    d.emit(["type":"response.created","response":["id":"s1"]])
    await d.settle()
    await m.wait(.seconds(10))
    #expect(m.retries == 0)
    let act = #"{"frame_id":"f_\#(d.fake.captures)","commands":[{"do":"type","text":" BLUE"}]}"#
    d.emit(["type":"response.output_item.done","item":["type":"function_call","call_id":"s-call","name":"act","arguments":act]])
    d.emit(["type":"response.completed"])
    await d.settle()
    #expect(d.typed == ["LIME-872"," BLUE"])
    await d.answer("BLUE is there.")
    await m.wait(.seconds(3))
    #expect(m.retries == 1 && !d.brain.idle)
    await d.answer("BLUE is there.")
    #expect(d.brain.idle && d.typed == ["LIME-872"," BLUE"])
    await m.wait(.seconds(60))
    try await d.loop.submit("Append ORANGE")
    await d.type(" ORANGE")
    await d.answer("ORANGE is there.")
    #expect(d.typed == ["LIME-872"," BLUE"," ORANGE"] && d.brain.idle)
}
// The user takes over while the merged reply is still running. Nothing is sent until they let go,
// and then the usual recheck carries the request.
@MainActor @Test func noRepeatWhileTheUserHasTheMac() async throws {
    let m = Merged(), d = m.d
    defer { m.finish() }
    try await m.open()
    try await m.race()
    await m.answerBoth { _ = try? d.brain.pause() }
    try #require(d.brain.paused)
    let sent = d.fake.sent.count
    await m.wait(.seconds(30))
    #expect(m.retries == 0 && d.fake.sent.count == sent && d.typed == ["LIME-872"])
    d.brain.resume()
    try await d.brain.reassess()
    await d.settle()
    #expect(m.retries == 0 && m.texts.contains { $0.contains("Append BLUE") })
    await d.type(" BLUE")
    // Dropped for the same reason: the request from before the takeover is still first in the queue.
    #expect(d.typed == ["LIME-872"])
    await m.wait(.seconds(3))
    #expect(m.retries == 1)
    await d.type(" BLUE")
    await d.answer("BLUE is there.")
    #expect(d.typed == ["LIME-872"," BLUE"] && d.brain.idle)
}
// Two typed requests can merge the same way.
@MainActor @Test func twoTypedRequestsMergedIntoOneAnswer() async throws {
    let m = Merged(), d = m.d
    defer { m.finish() }
    try await m.open()
    try await d.loop.submit("Append BLUE")
    try await d.loop.steer("Append BLUE and PINE")
    await m.answerBoth()
    #expect(d.typed == ["LIME-872"])
    await m.wait(.seconds(3))
    #expect(m.retries == 1)
    await d.type(" BLUE PINE")
    await d.answer("Both are there.")
    #expect(d.typed == ["LIME-872"," BLUE PINE"] && d.brain.idle)
}

@MainActor @Test func aScreenChangeCountsOnceItHoldsStill() {
    let loop = Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:Playback())
    let a = [UInt32](repeating:1,count:4000), b = [UInt32](repeating:2,count:4000)
    #expect(!loop.screenSettled(a) && !loop.screenSettled(a) && !loop.screenSettled(a))   // Still from the start.
    #expect(!loop.screenSettled(b))            // Changed.
    #expect(!loop.screenSettled(a))            // Still changing.
    #expect(!loop.screenSettled(a))            // Still once.
    #expect(loop.screenSettled(a))             // Still twice: settled.
    #expect(!loop.screenSettled(a))            // Reported once.
}

// The connection drops after a key press was sent and before the model saw the result.
// The app reconnects, tells the new connection what is uncertain, and holds the same
// action back once so the model looks first. Nothing is sent twice by the app.
@MainActor @Test func reconnectSeedsTheNewConnectionAndNeverReplays() async throws {
    let fake = Playback(), clock = ManualClock()
    let loop = Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:fake)
    loop.clock = clock
    loop.tasksEnabled = true
    var gaps = [Bool](), seeds = [[String]?](), posted = 0
    loop.onGap = { gaps.append($0) }
    let act = try JSONDecoder().decode(Act.self,from:Data(#"{"frame_id":"f_1","commands":[{"do":"type","text":"Dear Sam, the invoice is attached."}]}"#.utf8))
    _ = loop.board.handle(["op":"create","goal":"Write the letter to Sam"],turn:.user,request:1)
    let run = Task {
        try await loop.sustain(renew:true) { seed in
            seeds.append(seed)
            if seed == nil {
                #expect(loop.guardEffect(act,approved:false) == nil)
                posted += 1
                // The connection ends before the result is known.
                throw Failure(LiveBrain.closedMessage)
            }
            // The model, on the new connection, tries the very same batch.
            let held = try #require(loop.guardEffect(act,approved:false))
            #expect(held.results == [.skipped] && held.note?.isEmpty == false)
            // Having been made to look, it may decide the text is missing and send it.
            #expect(loop.guardEffect(act,approved:false) == nil)
            return "done"
        }
    }
    for _ in 0..<5000 where !clock.waiting(in:.seconds(1)) { await Task.yield() }
    #expect(gaps == [true] && loop.gaps.current)
    clock.advance(.seconds(1))
    #expect(try await run.value == "done")
    #expect(posted == 1 && seeds.count == 2)
    let seed = try #require(seeds[1]).joined(separator:"\n")
    #expect(seed.contains("Write the letter to Sam") && seed.contains("invoice is attached."))
    #expect(!seed.contains("Dear Sam") && !seed.contains("f_1"))   // Only a short tail of typed text, and no frame ids.
}

@MainActor @Test(arguments:["stop","harness","gaveUp"]) func reconnectEndsCleanly(route: String) async throws {
    let fake = Playback(), clock = ManualClock()
    let loop = Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:fake)
    loop.clock = clock
    loop.tasksEnabled = true
    var attempts = 0
    let run = Task {
        try await loop.sustain(renew:route != "harness") { _ in
            attempts += 1
            throw Failure(LiveBrain.closedMessage)
        }
    }
    switch route {
    case "stop":
        // Stop during the wait ends everything. No second connection is made.
        for _ in 0..<5000 where !clock.waiting(in:.seconds(1)) { await Task.yield() }
        loop.stop(control:.button)
        clock.advance(.seconds(60))
        #expect(try await run.value == "Stopped")
        #expect(attempts == 1)
    case "harness":
        // A harness run does not reconnect.
        await #expect(throws:(any Error).self) { try await run.value }
        #expect(attempts == 1)
    default:
        // Six failed tries, then the session ends and says so.
        for _ in 0..<200 {
            for _ in 0..<200 { await Task.yield() }
            clock.advance(.seconds(30))
            if run.isCancelled { break }
        }
        #expect(try await run.value.contains("could not be restored"))
        #expect(attempts == 7)
    }
}

// MARK: What memory keeps

@MainActor private func memoryDesk() throws -> (Desk, MemoryStore, URL) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-truth-" + UUID().uuidString)
    let store = try MemoryStore(directory:folder,enabled:true)
    let d = Desk()
    d.loop.memory = store
    return (d,store,folder)
}

// "I'm watching for READY" is an answer, and the task is still open. Memory must not call it finished.
@MainActor @Test func aWaitingTaskIsNeverRememberedAsFinished() async throws {
    let (d,store,folder) = try memoryDesk()
    defer { try? FileManager.default.removeItem(at:folder) }
    let run = Task { try await d.brain.run {} }
    defer { d.fake.close(); run.cancel() }
    d.emit(["type":"session.started"])
    await d.settle()
    try await d.loop.submit("When READY appears, write FINISH")
    let made = await d.tasks(["op":"create","goal":"When READY appears, write FINISH"])
    let id = try #require((made["task"] as? Object)?["id"] as? String)
    _ = await d.tasks(["op":"wait","id":id,"condition":"READY appears"])
    await d.answer("I'm watching for READY.")
    d.loop.settleEntry(answer:"I'm watching for READY.",refused:false)
    #expect(!store.tasks.contains { $0.reason == .success })
    // A second, ordinary request finishes and is remembered as finished.
    try await d.loop.submit("Write BLUE")
    await d.type("BLUE")
    d.loop.settleEntry(answer:"BLUE is written.",refused:false)
    #expect(store.tasks.filter { $0.reason == .success }.map(\.title) == ["Write BLUE"])
    // Stop with the watch still open: it is remembered once, as unfinished, with what it waited for.
    d.loop.stop(control:.button)
    let later = try MemoryStore(directory:folder,enabled:true)
    let open = later.unfinished()
    #expect(open.map(\.title) == ["When READY appears, write FINISH"])
    #expect(open.first?.summary?.contains("READY appears") == true)
    #expect(later.tasks.count == 2)
    #expect(later.briefing()?.contains("resume only if the user asks now") == true)
}

// A task the model marked done is finished. A declined or stalled request is not.
@MainActor @Test func onlyVerifiedDoneCountsAsFinished() async throws {
    let (d,store,folder) = try memoryDesk()
    defer { try? FileManager.default.removeItem(at:folder) }
    let run = Task { try await d.brain.run {} }
    defer { d.fake.close(); run.cancel() }
    d.emit(["type":"session.started"])
    await d.settle()
    try await d.loop.submit("Rename the sample file to Maple")
    let made = await d.tasks(["op":"create","goal":"Rename the sample file to Maple"])
    let id = try #require((made["task"] as? Object)?["id"] as? String)
    _ = await d.tasks(["op":"done","id":id,"result":"The file is now named Maple"])
    d.loop.settleEntry(answer:"Renamed.",refused:false)
    #expect(store.tasks.map(\.reason) == [.success] && store.tasks.first?.summary == "The file is now named Maple")
    try await d.loop.submit("Send the sample letter")
    d.loop.settleEntry(answer:"You declined, so nothing was sent.",refused:true)
    try await d.loop.submit("Keep checking the sample page")
    d.loop.settleEntry(answer:LiveBrain.stalledAnswer,refused:false)
    let reasons = Dictionary(uniqueKeysWithValues:store.tasks.map { ($0.title,$0.reason) })
    #expect(reasons["Send the sample letter"] == .paused && reasons["Keep checking the sample page"] == .paused)
    #expect(store.unfinished().count == 2)
}

// MARK: An open goal survives a crash

// Everything below uses a throwaway folder. A crash is a Loop that never gets stop, then a new store on the same file.
@MainActor private struct Watched {
    let d: Desk, store: MemoryStore, folder: URL, id: String, run: Task<String,Error>
    static let goal = "When READY appears, write FINISH"
    // The user asks for a watch, the model lists it, and answers.
    static func start(goal: String = goal, answered: Bool = true) async throws -> Watched {
        let (d,store,folder) = try memoryDesk()
        let run = Task { try await d.brain.run {} }
        d.emit(["type":"session.started"])
        await d.settle()
        try await d.loop.submit(goal)
        let made = await d.tasks(["op":"create","goal":goal])
        let id = try #require((made["task"] as? Object)?["id"] as? String)
        _ = await d.tasks(["op":"wait","id":id,"condition":"READY appears"])
        if answered {
            await d.answer("I'm watching for READY.")
            d.loop.settleEntry(answer:"I'm watching for READY.",refused:false)
        }
        return Watched(d:d,store:store,folder:folder,id:id,run:run)
    }
    func end() { d.fake.close(); run.cancel(); try? FileManager.default.removeItem(at:folder) }
    var bytes: Data? { try? Data(contentsOf:store.file) }
    // What a fresh launch finds, as Controller.loadMemory does it.
    func relaunch() throws -> MemoryStore {
        let next = try MemoryStore(directory:folder,enabled:true)
        next.closeAbandoned()
        return next
    }
}

@MainActor @Test(arguments:[true,false]) func aCrashLeavesAnOpenWatchOnceAsUnfinished(answered: Bool) async throws {
    let w = try await Watched.start(answered:answered)
    defer { w.end() }
    let next = try w.relaunch()
    #expect(next.tasks.map(\.title) == [Watched.goal])
    #expect(next.tasks.map(\.reason) == [.unexpectedExit])
    #expect(next.briefing()?.contains("resume only if the user asks now: " + Watched.goal) == true)
    // Closing it again adds nothing.
    #expect(next.closeAbandoned() == 0 && next.tasks.count == 1)
    // A new session with that memory has no goal, wakes for nothing and sends nothing.
    let d = Desk()
    d.loop.memory = next
    let run = Task { try await d.brain.run {} }
    defer { d.fake.close(); run.cancel() }
    d.emit(["type":"session.started"])
    await d.settle()
    let sent = d.fake.sent.count
    await d.loop.pump(changed:true,now:d.loop.clock.now)
    await d.settle()
    #expect(d.loop.openTasks == 0 && d.loop.title == nil && d.fake.sent.count == sent)
    #expect(next.tasks.map(\.reason) == [.unexpectedExit])
}

@MainActor @Test(arguments:["stop","quit","done","cancel"]) func anOpenGoalEndsOnceWithItsRealReason(way: String) async throws {
    let w = try await Watched.start()
    defer { w.end() }
    switch way {
    case "stop": w.d.loop.stop(control:.button)
    case "quit": w.d.loop.stop(control:.quit)
    case "done": _ = await w.d.tasks(["op":"done","id":w.id,"result":"FINISH is written"])
    default: _ = await w.d.tasks(["op":"cancel","id":w.id])
    }
    let reason = ["stop":"paused","quit":"appQuit","done":"success","cancel":"cancelled"][way]
    #expect(w.store.tasks.map(\.title) == [Watched.goal])
    #expect(w.store.tasks.map { $0.reason?.rawValue } == [reason])
    // A later Stop and a relaunch change nothing.
    let bytes = w.bytes
    w.d.loop.stop(control:.button)
    let next = try w.relaunch()
    #expect(w.bytes == bytes && next.tasks.map(\.id) == w.store.tasks.map(\.id))
    #expect(next.unfinished().count == (["stop","quit"].contains(way) ? 1 : 0))
}

@MainActor @Test func aRevisedGoalKeepsOneEntry() async throws {
    let w = try await Watched.start()
    defer { w.end() }
    try await w.d.loop.submit("Write DONE when READY appears")
    _ = await w.d.tasks(["op":"revise","id":w.id,"goal":"When READY appears, write DONE"])
    #expect(w.store.tasks.map(\.title) == ["When READY appears, write DONE"])
    #expect(try w.relaunch().tasks.map(\.reason) == [.unexpectedExit])
}

// A goal revised to hold a secret is not kept, and the old words are not kept as if they were still the goal.
@MainActor @Test func aRevisedGoalWithASecretLeavesNothing() async throws {
    let w = try await Watched.start()
    defer { w.end() }
    _ = await w.d.tasks(["op":"revise","id":w.id,"goal":"When READY appears, type the password is hunter2"])
    _ = await w.d.tasks(["op":"done","id":w.id,"result":"Typed"])
    w.d.loop.stop(control:.button)
    #expect(try w.relaunch().tasks.isEmpty)
    #expect(w.bytes.map { !String(decoding:$0,as:UTF8.self).contains("hunter2") } == true)
}

@MainActor @Test(arguments:["forget","erase"],["revise","done","cancel","stop"])
func aForgottenOpenGoalStaysForgotten(how: String, then: String) async throws {
    let w = try await Watched.start()
    defer { w.end() }
    if how == "erase" { try w.store.forgetAll() } else { for task in w.store.tasks { try w.store.forget(task.id) } }
    switch then {
    case "revise": _ = await w.d.tasks(["op":"revise","id":w.id,"goal":"When READY appears, write DONE"])
    case "done": _ = await w.d.tasks(["op":"done","id":w.id,"result":"FINISH is written"])
    case "cancel": _ = await w.d.tasks(["op":"cancel","id":w.id])
    default: break
    }
    w.d.loop.stop(control:.button)
    #expect(try w.relaunch().tasks.isEmpty)
}

@MainActor @Test(arguments:["revise","done","stop"]) func memoryTurnedOffWhileAGoalIsOpenWritesNothing(then: String) async throws {
    let w = try await Watched.start()
    defer { w.end() }
    try w.store.setEnabled(false)
    let bytes = w.bytes
    if then == "revise" { _ = await w.d.tasks(["op":"revise","id":w.id,"goal":"When READY appears, write DONE"]) }
    if then == "done" { _ = await w.d.tasks(["op":"done","id":w.id,"result":"FINISH is written"]) }
    if then == "stop" { w.d.loop.stop(control:.button) }
    #expect(w.bytes == bytes && w.store.tasks.isEmpty)
    // Erased while off: later changes still write nothing.
    try w.store.forgetAll()
    w.d.loop.stop(control:.button)
    #expect(w.bytes == nil)
}

// Finished while memory was off, then turned on again: Stop gives the real reason, without words from the time it was off.
@MainActor @Test func aGoalFinishedWhileOffIsNotLeftUnfinished() async throws {
    let w = try await Watched.start()
    defer { w.end() }
    try w.store.setEnabled(false)
    _ = await w.d.tasks(["op":"done","id":w.id,"result":"FINISH is written"])
    try w.store.setEnabled(true)
    w.d.loop.stop(control:.button)
    #expect(try w.relaunch().tasks.map(\.reason) == [.success] && w.store.tasks.first?.summary == nil)
}

@MainActor @Test func aFailedMemoryWriteLeavesTheGoalOpen() async throws {
    let w = try await Watched.start()
    func lock(_ on: Bool) { try? FileManager.default.setAttributes([.posixPermissions:on ? 0o500 : 0o700],ofItemAtPath:w.folder.path) }
    defer { lock(false); w.end() }
    lock(true)
    let revised = await w.d.tasks(["op":"revise","id":w.id,"goal":"When READY appears, write DONE"])
    #expect(revised["status"] as? String == "ok" && w.d.loop.openTasks == 1)
    lock(false)
    // The next change saves the goal it missed.
    _ = await w.d.tasks(["op":"wait","id":w.id,"condition":"READY appears"])
    #expect(try w.relaunch().tasks.map(\.title) == ["When READY appears, write DONE"])
}

// Two goals open at once have one entry each.
@MainActor @Test func twoOpenGoalsHaveOneEntryEach() async throws {
    let w = try await Watched.start()
    defer { w.end() }
    try await w.d.loop.submit("When BLUE appears, write RED")
    let made = await w.d.tasks(["op":"create","goal":"When BLUE appears, write RED"])
    let second = try #require((made["task"] as? Object)?["id"] as? String)
    w.d.loop.settleEntry(answer:"Watching.",refused:false)
    _ = await w.d.tasks(["op":"done","id":second,"result":"RED is written"])
    let next = try w.relaunch()
    #expect(next.tasks.map(\.title) == [Watched.goal,"When BLUE appears, write RED"])
    #expect(next.tasks.map(\.reason) == [.unexpectedExit,.success])
}

// The connection drops in the middle of a response with an approval open and a key held.
@MainActor @Test func aDropMidResponseLeavesASafeStateAndAVisibleGap() async throws {
    // The brain reports the loss as a closed session, even mid-response.
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in BatchResult([.ok])},confirm:{_ in false})
    brain.onAnswer = { _ in }
    let reading = Task { try await brain.run {} }
    fake.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    try await brain.submit("Write a line")
    fake.stream.yield(Data(#"{"type":"response.created","response":{"id":"mid"}}"#.utf8))
    for _ in 0..<200 { await Task.yield() }
    fake.close()
    do { _ = try await reading.value; Issue.record("Expected the loss to surface") }
    catch { #expect(String(describing:error) == LiveBrain.closedMessage) }

    let clock = ManualClock(), sink = ClickSink()
    let executor = TandemInput.Executor(testSink:sink)
    let loop = Loop(executor:executor,log:fake)
    loop.clock = clock
    loop.tasksEnabled = true
    var shown = [Bool](), seeds = [[String]?]()
    loop.onGap = { shown.append($0) }
    let risky = try JSONDecoder().decode(Act.self,from:Data(#"{"frame_id":"f_1","needs_confirmation":true,"commands":[{"do":"type","text":"Please pay the sample invoice today."}]}"#.utf8))
    let run = Task {
        try await loop.sustain(renew:true) { seed in
            seeds.append(seed)
            if seed == nil {
                // An approved send was dispatched, then the connection ended.
                #expect(loop.guardEffect(risky,approved:true) == nil)
                throw Failure(LiveBrain.closedMessage)
            }
            #expect(loop.gaps.current)          // Still shown as reconnecting until the new connection is up.
            loop.reconnected()
            // The same send is held back, then needs a new Yes. The old approval is gone.
            #expect(loop.guardEffect(risky,approved:false)?.results == [.skipped])
            #expect(loop.guardEffect(risky,approved:false)?.results == [.skipped])
            #expect(loop.guardEffect(risky,approved:true) == nil)
            return "done"
        }
    }
    for _ in 0..<5000 where !clock.waiting(in:.seconds(1)) { await Task.yield() }
    #expect(shown == [true] && executor.heldCount == 0 && !loop.paused)
    clock.advance(.seconds(1))
    #expect(try await run.value == "done")
    #expect(shown == [true,false] && !loop.gaps.current && loop.gaps.gaps.count == 1)
    #expect(fake.rows.contains { $0["type"] as? String == "connection_ended" } && fake.rows.contains { $0["type"] as? String == "reconnected" })
    #expect(try #require(seeds[1]).joined().contains("fresh screenshot"))
}

// MARK: Safety across a reconnect

// The user said No, then the connection dropped. On the new connection the same
// send is refused without a second prompt, however it is worded, until the user asks again.
@MainActor @Test func aDenialOutlivesTheConnectionUntilTheUserAsksAgain() async throws {
    let fake = Playback()
    let loop = Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:fake)
    loop.tasksEnabled = true
    func brain(_ asked: @escaping () -> Void, _ ran: @escaping () -> Void) -> (LiveBrain, Playback) {
        let wire = Playback()
        let live = LiveBrain(transport:wire,log:wire,capture:wire.shot,execute:{ _,_ in ran(); return BatchResult([.ok]) },
                             confirm:{ _ in asked(); return false })
        live.onAnswer = { _ in }
        loop.attachTasks(live)
        return (live,wire)
    }
    func risky(_ id: String, _ wire: Playback, text: String = "Pay now") -> Data {
        let arg: Object = ["frame_id":"f_\(wire.captures)","needs_confirmation":true,"commands":[["do":"type","text":text]]]
        let item: Object = ["type":"function_call","call_id":id,"name":"act",
                            "arguments":String(decoding:try! JSONSerialization.data(withJSONObject:arg),as:UTF8.self)]
        return try! JSONSerialization.data(withJSONObject:["type":"response.output_item.done","item":item] as Object)
    }
    var asked = 0, ran = 0
    // First connection: the user declines.
    let (first,wire1) = brain({ asked += 1 },{ ran += 1 })
    let run1 = Task { try await first.run {} }
    wire1.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    try await first.submit("Pay the sample invoice")
    wire1.stream.yield(risky("pay1",wire1))
    for _ in 0..<5000 where !loop.denialStanding { await Task.yield() }
    #expect(asked == 1 && ran == 0 && loop.denialStanding)
    wire1.close(); run1.cancel()
    // Second connection, as after a reconnect.
    let (second,wire2) = brain({ asked += 1 },{ ran += 1 })
    loop.restore(second)
    let run2 = Task { try await second.run {} }
    defer { wire2.close(); run2.cancel() }
    wire2.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    for _ in 0..<400 { await Task.yield() }
    wire2.stream.yield(risky("pay2",wire2))
    wire2.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    for _ in 0..<2000 { await Task.yield() }
    wire2.stream.yield(risky("pay3",wire2,text:"Submit payment"))
    wire2.stream.yield(Data(#"{"type":"response.completed"}"#.utf8))
    for _ in 0..<2000 { await Task.yield() }
    // Neither retry asked the user or ran.
    #expect(asked == 1 && ran == 0)
    #expect(wire2.rows.filter { $0["type"] as? String == "decision" && $0["repeat"] as? Bool == true }.count == 2)
    // The user asks again. That is fresh intent: the prompt returns, and a new connection would not carry the No.
    try await second.submit("Yes, do pay the sample invoice")
    loop.board.userSpoke()
    wire2.stream.yield(risky("pay4",wire2))
    for _ in 0..<5000 where asked < 2 { await Task.yield() }
    #expect(asked == 2 && ran == 0)
}

@MainActor @Test func aNewRequestClearsTheStandingDenial() async throws {
    let d = Desk()
    let run = Task { try await d.brain.run {} }
    defer { d.fake.close(); run.cancel() }
    d.emit(["type":"session.started"])
    await d.settle()
    try await d.loop.submit("Send the sample letter")
    d.brain.onRefused?()
    #expect(d.loop.denialStanding)
    try await d.loop.submit("Now write a line instead")
    #expect(!d.loop.denialStanding)
}

// The connection drops while the user's hands are on the Mac. The new connection starts
// paused: it sends no screenshot and runs nothing until the app resumes it after quiet.
@MainActor @Test(arguments:["pausedBefore","touchedBeforeDrop","touchedDuringBackoff"]) func takeoverPauseSurvivesAReconnect(route: String) async throws {
    let fake = Playback(), clock = ManualClock()
    let executor = TandemInput.Executor(testSink:ClickSink())
    let loop = Loop(executor:executor,log:fake)
    loop.clock = clock
    loop.tasksEnabled = true
    var pauses = [String]()
    loop.onPause = { pauses.append($0) }
    let old = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in BatchResult([.ok])},confirm:{_ in false})
    old.onAnswer = { _ in }
    loop.enableTakeover(old,bridge:ToolBridge(executor:executor))
    try await loop.submit("Type the numbers 1 to 20")
    if route == "pausedBefore" {
        executor.observe(.init(kind:.keyDown,keyCode:7,time:1))
        #expect(throws:InputFailure.interrupted) { try loop.checkInput() }
        try #require(loop.paused && pauses.count == 1)
    }
    var ran = 0
    let wire = Playback()
    let run = Task {
        try await loop.sustain(renew:true) { seed in
            if seed == nil {
                // In the second route the key arrives after the last check and before the drop.
                if route == "touchedBeforeDrop" { executor.observe(.init(kind:.keyDown,keyCode:7,time:1)) }
                throw Failure(LiveBrain.closedMessage)
            }
            #expect(seed?.contains { $0.contains("The user is using the Mac") } == true)
            let live = LiveBrain(transport:wire,log:wire,capture:wire.shot,execute:{_,_ in ran += 1; return BatchResult([.ok])},confirm:{_ in false})
            live.onAnswer = { _ in }
            loop.restore(live)
            var expiry = 0
            live.onExpiry = { _ in expiry += 1 }
            live.seed = seed ?? []
            // As in the app: the gap ends only when the new session has started.
            let reading = Task { try await live.run { loop.enableTakeover(live,bridge:ToolBridge(executor:executor)); loop.reconnected() } }
            for _ in 0..<400 { await Task.yield() }
            #expect(loop.reconnecting && !loop.resume(control:.quiet))   // Connected, not yet started: still no resume.
            wire.stream.yield(Data(#"{"type":"session.started","session":{"expires_at":1900000000}}"#.utf8))
            for _ in 0..<400 { await Task.yield() }
            // The start completes while paused: ready, expiry read, seed sent, and no screenshot.
            #expect(!loop.reconnecting && expiry == 1 && wire.captures == 0)
            #expect(wire.rows.filter { $0["type"] as? String == "seeded" }.count == 1)
            // Paused from the first moment: no screenshot went out and an action from the model is turned away.
            #expect(live.paused && loop.paused && wire.captures == 0)
            let arg: Object = ["frame_id":"f_1","commands":[["do":"type","text":"21"]]]
            let item: Object = ["type":"function_call","call_id":"early","name":"act",
                                "arguments":String(decoding:try JSONSerialization.data(withJSONObject:arg),as:UTF8.self)]
            wire.stream.yield(try JSONSerialization.data(withJSONObject:["type":"response.output_item.done","item":item] as Object))
            for _ in 0..<400 { await Task.yield() }
            #expect(ran == 0 && wire.rows.contains { $0["type"] as? String == "interrupted_call" && $0["call_id"] as? String == "early" })
            // Hands still: the app resumes, and only then is a fresh screenshot sent with the earlier request.
            #expect(loop.resume(control:.quiet))
            try await loop.reassess()
            #expect(wire.captures == 1 && !live.paused)
            let notes = wire.sent.compactMap { $0["item"] as? Object }.compactMap { $0["content"] as? [Object] }.flatMap { $0 }.compactMap { $0["text"] as? String }
            #expect(notes.contains { $0.contains("previous_request") && $0.contains("Type the numbers 1 to 20") })
            wire.close(); reading.cancel()
            return "done"
        }
    }
    for _ in 0..<5000 where !clock.waiting(in:.seconds(1)) { await Task.yield() }
    if route == "touchedDuringBackoff" {
        // The key arrives while Tandem is waiting to reconnect.
        #expect(!loop.paused && pauses.isEmpty)
        executor.observe(.init(kind:.keyDown,keyCode:7,time:1))
    } else {
        #expect(loop.paused && pauses.count == 1)
    }
    #expect(loop.reconnecting && !loop.resume(control:.quiet))     // Nothing to resume during the gap.
    clock.advance(.seconds(1))
    #expect(try await run.value == "done")
    #expect(!loop.reconnecting && pauses.count == 1)
}

// A dead link is noticed without waiting for the data channel to close.
@MainActor @Test func aDeadTransportStartsRecoveryAndAWaveringOneGetsTime() async throws {
    let clock = ManualClock()
    var live = Liveness()
    let start = clock.now
    // Up, wavering for 14 s, healed, wavering again for 15 s, then down.
    let steps: [(TransportLink,Int)] = [(.up,0),(.wavering,0),(.wavering,14),(.up,14),(.wavering,20),(.wavering,34),(.wavering,35),(.down,36)]
    var verdicts = [Bool]()
    for (link,second) in steps { verdicts.append(live.lost(link,now:start + .seconds(second))) }
    #expect(verdicts == [false,false,false,false,false,false,true,true])

    let fake = Playback()
    let loop = Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:fake)
    loop.clock = clock
    loop.tasksEnabled = true
    loop.onAnswer = { _ in }
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in BatchResult([.ok])},confirm:{_ in false})
    brain.onAnswer = { _ in }
    loop.enableTakeover(brain,bridge:ToolBridge(executor:TandemInput.Executor(testSink:ClickSink())))
    let run = Task { try await brain.run {} }
    fake.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    for _ in 0..<200 { await Task.yield() }
    loop.transport(.up,now:clock.now)
    loop.transport(.wavering,now:clock.now)
    #expect(!fake.rows.contains { $0["type"] as? String == "transport_lost" })
    loop.transport(.down,now:clock.now)
    #expect(fake.rows.contains { $0["type"] as? String == "transport_lost" })
    // The brain ends as a lost connection, which is what starts the reconnect.
    do { _ = try await run.value; Issue.record("Expected the read to end") }
    catch { #expect(String(describing:error) == LiveBrain.closedMessage) }
    // Nothing can be sent on the closed connection: a wake is refused and the pump does not crash.
    #expect(try await brain.wake("late") == false)
    #expect(throws:(any Error).self) { try brain.text("late") }
    await loop.pump(changed:true,now:clock.now)
    // After Stop a dead link starts nothing.
    loop.stop(control:.button)
    let rows = fake.rows.count
    loop.transport(.down,now:clock.now)
    #expect(fake.rows.count == rows)
}

// A forced swap inside the last 30 seconds voids an open approval. The Yes that
// arrives afterwards approves nothing, and the action needs a new prompt.
@MainActor @Test func aForcedSwapVoidsAnOpenApproval() async throws {
    let fake = Playback(), clock = ManualClock()
    let executor = TandemInput.Executor(testSink:ClickSink())
    let loop = Loop(executor:executor,log:fake)
    loop.clock = clock
    loop.tasksEnabled = true
    loop.onAnswer = { _ in }
    let (answer, reply) = AsyncStream<Void>.makeStream()
    var ran = 0, asked = 0
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{ _,approved in
        if approved { ran += 1 }
        return BatchResult([.ok])
    },confirm:{ _ in
        asked += 1
        for await _ in answer {}
        return true    // The user's Yes, arriving after the swap began.
    })
    brain.onAnswer = { _ in }
    loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
    let run = Task { try await brain.run {} }
    fake.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    try await loop.submit("Send the sample letter")
    let arg: Object = ["frame_id":"f_\(fake.captures)","needs_confirmation":true,"commands":[["do":"type","text":"Send"]]]
    let item: Object = ["type":"function_call","call_id":"send","name":"act",
                        "arguments":String(decoding:try JSONSerialization.data(withJSONObject:arg),as:UTF8.self)]
    fake.stream.yield(try JSONSerialization.data(withJSONObject:["type":"response.output_item.done","item":item] as Object))
    for _ in 0..<5000 where asked == 0 { await Task.yield() }
    try #require(asked == 1)
    // Ten seconds before the service ends the connection, with the approval still open.
    loop.policy.connected(expiresAt:clock.now + .seconds(10))
    loop.considerRenewal()
    #expect(fake.rows.contains { $0["type"] as? String == "renewal" && $0["forced"] as? Bool == true })
    reply.finish()
    do { _ = try await run.value } catch {}
    for _ in 0..<400 { await Task.yield() }
    #expect(ran == 0)
    #expect(executor.heldCount == 0)
}

// Codex's handshake case: a connection that starts paused still reports ready, reads
// its expiry and sends its seed. It sends no screenshot until the app resumes it.
@MainActor @Test func aPausedConnectionStillCompletesItsStart() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in BatchResult([])},confirm:{_ in false})
    brain.startPaused("write ALPHA")
    var ready = 0, expiry = 0
    brain.onExpiry = { _ in expiry += 1 }
    brain.seed = ["Goal ALPHA is pending."]
    let run = Task { try await brain.run { ready += 1 } }
    defer { fake.close(); run.cancel() }
    fake.stream.yield(Data(#"{"type":"session.started","session":{"expires_at":1900000000}}"#.utf8))
    fake.stream.yield(Data(#"{"type":"session.started","session":{"expires_at":1900000000}}"#.utf8))   // A duplicate changes nothing.
    for _ in 0..<5000 where ready == 0 { await Task.yield() }
    for _ in 0..<200 { await Task.yield() }
    #expect(ready == 1 && expiry == 1 && fake.captures == 0)
    #expect(fake.rows.filter { $0["type"] as? String == "seeded" }.count == 1)
    brain.resume()
    try await brain.reassess()
    #expect(fake.captures == 1)
}

// A harness deadline counts while there is no connection, and after the user touched the Mac.
// Esc twice during the wait still ends the session.
@MainActor @Test(arguments:["deadline","escape"]) func theGapStillHonorsTheDeadlineAndEscape(route: String) async throws {
    let fake = Playback(), clock = ManualClock()
    let executor = TandemInput.Executor(testSink:ClickSink())
    let loop = Loop(executor:executor,log:fake)
    loop.clock = clock
    loop.tasksEnabled = true
    loop.onPause = { _ in }
    var attempts = 0
    let limit = clock.now + .seconds(86_400)
    let run = Task {
        try await loop.sustain(renew:true,deadline:route == "deadline" ? limit : nil) { _ in
            attempts += 1
            throw Failure(LiveBrain.closedMessage)
        }
    }
    for _ in 0..<5000 where !clock.waiting(in:.seconds(1)) { await Task.yield() }
    executor.observe(.init(kind:.mouseMove,time:1))       // The user is active during the wait.
    if route == "escape" {
        for time in [2.0,2.1] { executor.observe(.init(kind:.keyDown,keyCode:53,time:time)) }
        clock.advance(.seconds(1))
        _ = try await run.value
        #expect(attempts == 1 && fake.rows.contains { $0["type"] as? String == "stop" && $0["control"] as? String == "inputTap" })
    } else {
        // Reconnects keep failing for a day. The deadline, not the retry count, ends it here.
        loop.policy = RenewalPolicy(clock:clock,settings:.init(maxTries:1_000_000))
        clock.advance(.seconds(86_400))
        for _ in 0..<2000 { await Task.yield() }
        clock.advance(.seconds(60))
        #expect(try await run.value == "Timeout")
    }
}

// The composer names the goal being worked on, and goes back to the watch when that goal is done.
@MainActor @Test func theTitleFollowsTheTaskBeingWorkedOn() async throws {
    let d = Desk()
    let run = Task { try await d.brain.run {} }
    defer { d.fake.close(); run.cancel() }
    d.emit(["type":"session.started"])
    await d.settle()
    try await d.loop.submit("When READY appears, write GOLD")
    let made = await d.tasks(["op":"create","goal":"When READY appears, write GOLD"])
    let watch = try #require((made["task"] as? Object)?["id"] as? String)
    _ = await d.tasks(["op":"wait","id":watch,"condition":"READY appears"])
    await d.answer("Watching.")
    #expect(d.loop.title == "When READY appears, write GOLD")
    try await d.loop.submit("Write BLUE")
    let second = await d.tasks(["op":"create","goal":"Write BLUE"])
    let blue = try #require((second["task"] as? Object)?["id"] as? String)
    #expect(d.loop.title == "Write BLUE" && d.loop.openTasks == 2)
    await d.type("BLUE")
    #expect(d.loop.title == "Write BLUE")
    _ = await d.tasks(["op":"done","id":blue,"result":"BLUE written"])
    #expect(d.loop.title == "When READY appears, write GOLD" && d.loop.openTasks == 1)
}

// Every connection schedules its own renewal. The old deadline is dropped when a
// connection is replaced, and the new one is kept when the new session starts.
@MainActor @Test func everyConnectionRearmsItsOwnRenewal() async throws {
    let fake = Playback(), clock = ManualClock()
    let loop = Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:fake)
    loop.clock = clock
    loop.tasksEnabled = true
    loop.onAnswer = { _ in }
    var peers = 0, between = [RenewalPolicy.Decision](), early = [RenewalPolicy.Decision](), due = [RenewalPolicy.Decision]()
    let result = try await loop.sustain(renew:true) { seed in
        peers += 1
        // Before this connection reports its expiry, the previous deadline schedules nothing.
        between.append(loop.policy.decide(busy:Busy(),nextReady:true))
        let wire = Playback()
        let live = LiveBrain(transport:wire,log:wire,capture:wire.shot,execute:{_,_ in BatchResult([])},confirm:{_ in false})
        live.onAnswer = { _ in }
        loop.attachTasks(live)
        live.onExpiry = { _ in loop.policy.connected(expiresAt:clock.now + .seconds(7200)) }
        let reading = Task { try await live.run {
            loop.enableTakeover(live,bridge:ToolBridge(executor:TandemInput.Executor(testSink:ClickSink())))
            if seed == nil { loop.policy.up() } else { loop.reconnected() }
        } }
        wire.stream.yield(Data(#"{"type":"session.started","session":{"expires_at":1900000000}}"#.utf8))
        for _ in 0..<400 { await Task.yield() }
        clock.advance(.seconds(6599))
        early.append(loop.policy.decide(busy:Busy(),nextReady:true))
        clock.advance(.seconds(2))
        due.append(loop.policy.decide(busy:Busy(),nextReady:true))
        if peers == 3 { wire.close(); reading.cancel(); return "three peers" }
        // The app swaps at this quiet moment, which closes the connection.
        loop.considerRenewal()
        do { _ = try await reading.value } catch {}
        throw Failure(LiveBrain.closedMessage)
    }
    #expect(result == "three peers" && peers == 3)
    #expect(between == [.none,.none,.none])
    #expect(early == [.none,.none,.none])
    #expect(due == [.swap,.swap,.swap])
    #expect(fake.rows.filter { $0["type"] as? String == "renewal" }.count == 2)
    #expect(fake.rows.filter { $0["type"] as? String == "connection_ended" && $0["planned"] as? Bool == true }.count == 2)
}

// The seed keeps only the newest 20 requests. A task still names the request it came from.
@MainActor @Test func tasksKeepTheirOwnRequestNumberPastTheHistoryLimit() async throws {
    let d = Desk()
    let run = Task { try await d.brain.run {} }
    defer { d.fake.close(); run.cancel() }
    d.emit(["type":"session.started"])
    await d.settle()
    func answer() async {
        d.responses += 1
        d.emit(["type":"response.created","response":["id":"r\(d.responses)"]])
        d.emit(["type":"response.output_text.done","text":"Done"])
        d.emit(["type":"response.completed"])
        await d.settle()
    }
    var shown = [Int]()
    for n in 1...25 {
        try await d.loop.submit("Write line \(n)")
        await d.settle()
        let out = await d.tasks(["op":"create","goal":"Write line \(n)"])
        shown.append(try #require((out["task"] as? Object)?["request"] as? Int))
        await answer()
    }
    #expect(shown == Array(1...25))
    #expect(d.loop.board.items.map(\.request) == Array(1...25))
    // The history sent to a new connection keeps its limit.
    #expect(d.loop.requests.count == 20 && d.loop.requests.first == "Write line 6")
    // The same words again are still one request, and a revision takes the newest number.
    try await d.loop.submit("Write line 25")
    await d.settle()
    _ = await d.tasks(["op":"create","goal":"Write line 25 again"])
    await answer()
    try await d.loop.submit("Make line 3 shorter")
    await d.settle()
    _ = await d.tasks(["op":"revise","id":"t3","goal":"Write a shorter line 3"])
    await answer()
    #expect(d.loop.board.items.last?.request == 25)
    #expect(d.loop.board.items[2].request == 26 && d.loop.board.items[3].request == 4)
    // A replacement connection continues the count.
    let next = LiveBrain(transport:Playback(),log:d.fake,capture:d.fake.shot,execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    d.loop.attachTasks(next)
    let later = next.appTool?("tasks",#"{"op":"create","goal":"After the reconnect"}"#,true)
    #expect((later?["task"] as? Object)?["request"] as? Int == 26)
}

@MainActor @Test func failedWakeLeavesTheNextChangeEligible() async throws {
    let d = Desk()
    let run = Task { try await d.brain.run {} }
    defer { d.fake.close(); run.cancel() }
    d.emit(["type":"session.started"])
    await d.settle()
    _ = d.loop.board.handle(["op":"create","goal":"Watch for READY"],turn:.user,request:1)
    _ = d.loop.board.handle(["op":"wait","condition":"READY","id":"t1"],turn:.user,request:1)
    d.fake.failNextSend = true
    await d.loop.pump(changed:true,now:d.clock.now)
    try #require(d.fake.rows.contains { $0["type"] as? String == "watch_wake_failed" })
    d.clock.advance(.seconds(6))
    await d.loop.pump(changed:true,now:d.clock.now)
    #expect(d.wakes == 2 && d.brain.hostTurn)
}

@MainActor @Test(arguments:[false,true])
func rearmingAWatchDoesNotCountAsProgress(reword: Bool) async throws {
    let d = Desk()
    let run = Task { try await d.brain.run {} }
    defer { d.fake.close(); run.cancel() }
    d.emit(["type":"session.started"])
    await d.settle()
    _ = d.loop.board.handle(["op":"create","goal":"Watch for READY"],turn:.user,request:1)
    _ = d.loop.board.handle(["op":"wait","condition":"READY","id":"t1"],turn:.user,request:1)
    for i in 1...3 {
        d.clock.advance(.seconds(6))
        await d.loop.pump(changed:true,now:d.clock.now)
        try #require(d.wakes == i)
        let condition = reword ? "READY check \(i)" : "READY"
        let reply = await d.tasks(["op":"wait","condition":condition,"id":"t1"])
        try #require(reply["status"] as? String == "ok")
        await d.answer("Still waiting")
        await d.loop.pump(changed:false,now:d.clock.now)
    }
    #expect(d.loop.board.open.first?.watch?.paused == true)
}

@MainActor @Test func automaticWakeCannotClaimUserAuthorship() async throws {
    let d = Desk()
    let run = Task { try await d.brain.run {} }
    defer { d.fake.close(); run.cancel() }
    var origins = [Bool]()
    d.brain.memory = { _, json in
        let fields = (try? JSONSerialization.jsonObject(with:Data(json.utf8))) as? Object
        origins.append(fields?["asked"] as? Bool == true)
        return ["status":"saved"]
    }
    d.emit(["type":"session.started"])
    await d.settle()
    try await d.loop.submit("Remember Iris and watch for READY")
    await d.call("remember",["text":"Iris","asked":true])
    let made = await d.tasks(["op":"create","goal":"Watch for READY"])
    let id = try #require((made["task"] as? Object)?["id"] as? String)
    _ = await d.tasks(["op":"wait","id":id,"condition":"READY appears"])
    await d.answer("Watching.")
    d.clock.advance(.seconds(10))
    await d.loop.pump(changed:true,now:d.clock.now)
    try #require(d.brain.hostTurn)
    await d.call("remember",["text":"On screen","asked":true])
    #expect(origins == [true,false])
}

// A close during an effect can reach send() before the event reader observes EOF.
// Use a real local channel without ever connecting it to a service.
@MainActor @Test(arguments:["closed","connecting","protocol"])
func firstPeerReplyFailure(route: String) async throws {
    let log = Playback()
    let loop = Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:log)
    let peer = try Session(model:.live,wave:WaveDevice(),log:log)
    defer { peer.close() }
    var attempts = 0
    do {
        let value = try await loop.sustain(renew:true) { seed in
            attempts += 1
            if seed != nil { return "reconnected" }
            if route == "protocol" { throw Failure("Unexpected protocol event") }
            if route == "closed" { peer.close() }
            try peer.send(["type":"tool.result"])
            return "unexpected send"
        }
        #expect(route == "closed" && value == "reconnected" && attempts == 2)
    } catch {
        let message = String(describing:error)
        #expect(attempts == 1)
        #expect((route == "connecting" && message.hasPrefix("Data channel send failed")) ||
                (route == "protocol" && message == "Unexpected protocol event"))
    }
    let gaps = log.rows.filter { $0["type"] as? String == "connection_ended" }
    #expect(gaps.count == (route == "closed" ? 1 : 0))
}

// A watch is set, the connection drops, READY appears while there is no connection,
// the session reconnects, FINISH is written once on a fresh screenshot, and Stop then
// ends everything: a late action from the model does not run and no further wake starts.
@MainActor @Test func watchSurvivesADropThenFinishesOnceThenStops() async throws {
    let log = Playback(), clock = ManualClock()
    let executor = TandemInput.Executor(testSink:ClickSink())
    let loop = Loop(executor:executor,log:log)
    loop.clock = clock
    loop.tasksEnabled = true
    loop.onAnswer = { _ in }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-extra-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true)
    loop.memory = store
    var gaps = [Bool](), typed = [String](), peers = [Playback](), seeds = [[String]?]()
    loop.onGap = { gaps.append($0) }
    var live: LiveBrain?
    var responses = 0
    func settle() async { for _ in 0..<400 { await Task.yield() } }
    func emit(_ wire: Playback, _ object: Object) { wire.stream.yield(try! JSONSerialization.data(withJSONObject:object)) }
    func call(_ wire: Playback, _ name: String, _ arguments: Object) async -> Object {
        responses += 1
        let id = "c\(responses)"
        emit(wire,["type":"response.created","response":["id":"r\(responses)"]])
        let text = String(decoding:try! JSONSerialization.data(withJSONObject:arguments),as:UTF8.self)
        emit(wire,["type":"response.output_item.done","item":["type":"function_call","call_id":id,"name":name,"arguments":text]])
        emit(wire,["type":"response.completed"])
        await settle()
        let output = wire.sent.compactMap { $0["item"] as? Object }.last { $0["call_id"] as? String == id }
        let label = ((output?["output"] as? [Object])?.first?["text"] as? String) ?? "{}"
        return (try? JSONSerialization.jsonObject(with:Data(label.utf8)) as? Object) ?? [:]
    }
    func answer(_ wire: Playback, _ text: String) async {
        responses += 1
        emit(wire,["type":"response.created","response":["id":"r\(responses)"]])
        emit(wire,["type":"response.output_text.done","text":text])
        emit(wire,["type":"response.completed"])
        await settle()
    }
    // The script each connection plays, run from inside the product's own reconnect loop.
    let session = Task { () -> String in
        try await loop.sustain(renew:true) { seed in
            seeds.append(seed)
            let wire = Playback()
            peers.append(wire)
            let brain = LiveBrain(transport:wire,log:wire,capture:wire.shot,execute:{ act,approved in
                if let held = loop.guardEffect(act,approved:approved) { return held }
                for case .type(let text)? in act.commands { typed.append(text) }
                let result = BatchResult([.ok])
                loop.effectFinished(result)
                return result
            },confirm:{ _ in false })
            brain.onAnswer = { loop.settleEntry(answer:$0,refused:false) }
            loop.attachTasks(brain)
            brain.seed = seed ?? []
            if seed != nil { loop.restore(brain) }
            live = brain
            return try await brain.run {
                loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
                if seed == nil { loop.policy.up() } else { loop.reconnected() }
            }
        }
    }
    // Connection 1: the user sets the watch.
    for _ in 0..<2000 where peers.isEmpty { await Task.yield() }
    let first = try #require(peers.first)
    emit(first,["type":"session.started"])
    await settle()
    try await loop.submit("When READY appears in the worksheet, write FINISH once")
    let made = await call(first,"tasks",["op":"create","goal":"When READY appears in the worksheet, write FINISH once"])
    let id = try #require((made["task"] as? Object)?["id"] as? String)
    #expect(await call(first,"tasks",["op":"wait","id":id,"condition":"READY appears in the worksheet"])["status"] as? String == "ok")
    await answer(first,"I'm watching for READY.")
    #expect(loop.openTasks == 1 && typed.isEmpty)
    // The connection drops.
    first.close()
    for _ in 0..<5000 where !clock.waiting(in:.seconds(1)) { await Task.yield() }
    #expect(gaps == [true] && loop.reconnecting)
    // READY appears while there is no connection. Nothing can wake, and nothing is lost.
    await loop.pump(changed:true,now:clock.now)
    #expect(log.rows.filter { $0["type"] as? String == "watch_wake" }.isEmpty)
    clock.advance(.seconds(1))
    for _ in 0..<5000 where peers.count < 2 { await Task.yield() }
    // Connection 2: told what is open, then woken for the change it missed.
    let second = try #require(peers.last)
    let seed = try #require(seeds.last ?? nil).joined(separator:"\n")
    #expect(seed.contains("READY appears in the worksheet") && seed.contains("fresh screenshot"))
    emit(second,["type":"session.started"])
    await settle()
    #expect(gaps == [true,false] && !loop.reconnecting && second.captures == 1)
    clock.advance(.seconds(6))
    await loop.pump(changed:false,now:clock.now)
    try #require(log.rows.filter { $0["type"] as? String == "watch_wake" }.count == 1)
    #expect(live?.hostTurn == true && second.captures == 2)
    // The model first tries the screenshot from before the wake. That is refused.
    _ = await call(second,"act",["frame_id":"f_1","commands":[["do":"type","text":"STALE"]]])
    #expect(typed.isEmpty)
    _ = await call(second,"act",["frame_id":"f_\(second.captures)","commands":[["do":"type","text":"FINISH"]]])
    #expect(typed == ["FINISH"])
    #expect(await call(second,"tasks",["op":"done","id":id,"result":"READY appeared and FINISH was written once"])["status"] as? String == "ok")
    #expect(await call(second,"tasks",["op":"done","id":id,"result":"again"])["status"] as? String == "failed")
    await answer(second,"READY appeared, so I wrote FINISH.")
    #expect(loop.openTasks == 0)
    // A second watch is opened, then the user presses Stop.
    try await loop.submit("Now watch for DONE and write END")
    let again = await call(second,"tasks",["op":"create","goal":"Watch for DONE and write END"])
    let later = try #require((again["task"] as? Object)?["id"] as? String)
    _ = await call(second,"tasks",["op":"wait","id":later,"condition":"DONE appears"])
    await answer(second,"Watching for DONE.")
    loop.stop(control:.button)
    #expect(try await session.value == "Stopped")
    // After Stop: a late action does not run, no wake starts, and nothing reconnects.
    emit(second,["type":"response.output_item.done","item":["type":"function_call","call_id":"late","name":"act",
        "arguments":"{\"frame_id\":\"f_\(second.captures)\",\"commands\":[{\"do\":\"type\",\"text\":\"END\"}]}"]])
    clock.advance(.seconds(600))
    await loop.pump(changed:true,now:clock.now)
    await settle()
    #expect(typed == ["FINISH"] && peers.count == 2 && executor.heldCount == 0)
    #expect(log.rows.filter { $0["type"] as? String == "watch_wake" }.count == 1)
    // Memory: the finished watch is finished, the stopped one is unfinished and waits for the user.
    let saved = try MemoryStore(directory:folder,enabled:true)
    #expect(saved.tasks.filter { $0.reason == .success }.map(\.title) == ["When READY appears in the worksheet, write FINISH once"])
    #expect(saved.unfinished().map(\.title) == ["Watch for DONE and write END"])
    print("EXTRA typed",typed,"peers",peers.count,"gaps",gaps,"wakes",log.rows.filter { $0["type"] as? String == "watch_wake" }.count,
          "finished",saved.tasks.filter { $0.reason == .success }.count,"unfinished",saved.unfinished().count)
}

// A cancelled tool can end the first peer before the reader sees EOF.
@MainActor @Test(arguments:["down","cancel","swap","takeover","stop","tool-error"])
func transportEndsDuringTool(route: String) async throws {
    let wire = Playback(), executor = TandemInput.Executor(testSink:ClickSink())
    let loop = Loop(executor:executor,log:wire)
    loop.tasksEnabled = true
    loop.onAnswer = { _ in }
    loop.onPause = { _ in }
    var attempts = 0, effects = 0
    let (gate, open) = AsyncStream<Void>.makeStream()
    let brain = LiveBrain(transport:wire,log:wire,capture:wire.shot,execute:{ _,_ in
        effects += 1
        for await _ in gate {}
        if route == "cancel" { try Task.checkCancellation() }
        if route == "tool-error" { throw InputFailure.interrupted }
        return BatchResult([.ok])
    },confirm:{ _ in false })
    brain.onAnswer = { _ in }
    let session = Task {
        try await loop.sustain(renew:true) { seed in
            attempts += 1
            if seed != nil { return "reconnected" }
            return try await brain.run {
                loop.enableTakeover(brain,bridge:ToolBridge(executor:executor))
                loop.policy.up()
                try await loop.submit("Type the sample line")
            }
        }
    }
    defer { open.finish(); wire.close(); session.cancel() }
    wire.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    wire.stream.yield(Data(#"{"type":"response.output_item.done","item":{"type":"function_call","call_id":"a","name":"act","arguments":"{\"frame_id\":\"f_2\",\"commands\":[{\"do\":\"type\",\"text\":\"x\"}]}"}}"#.utf8))
    for _ in 0..<10000 where effects == 0 { await Task.yield() }
    try #require(effects == 1)
    if route == "swap" {
        loop.policy.connected(expiresAt:.now + .seconds(10))
        loop.considerRenewal()
    } else if route != "tool-error" {
        if route == "takeover" { executor.observe(.init(kind:.mouseMove,time:1)) }
        loop.transport(.down,now:.now)
        if route == "stop" { loop.stop(control:.button) }
    }
    open.finish()
    if route == "tool-error" {
        do { _ = try await session.value; Issue.record("Unexpected retry") }
        catch { #expect(error as? InputFailure == .interrupted) }
        #expect(attempts == 1)
    } else if route == "stop" {
        #expect(try await session.value == "Stopped")
        #expect(attempts == 1)
    } else {
        #expect(try await session.value == "reconnected")
        #expect(attempts == 2)
        #expect(loop.paused == (route == "takeover"))
        let gaps = wire.rows.filter { $0["type"] as? String == "connection_ended" }
        #expect(gaps.count == 1 && gaps.first?["planned"] as? Bool == (route == "swap"))
    }
    #expect(effects == 1 && executor.heldCount == 0)
}

@MainActor @Test(arguments:["quiet","stop","stop-while-paused","typed"])
func pausedStartWithoutSavedRequest(route: String) async throws {
    let wire = Playback()
    let brain = LiveBrain(transport:wire,log:wire,capture:wire.shot,execute:{_,_ in BatchResult([])},confirm:{_ in false})
    brain.startPaused("")
    var ready = false
    let run = Task { try await brain.run { ready = true } }
    defer { wire.close(); run.cancel() }
    wire.stream.yield(Data(#"{"type":"session.started"}"#.utf8))
    for _ in 0..<5000 where !ready { await Task.yield() }
    try #require(ready && wire.captures == 0)
    if route == "stop-while-paused" { try brain.stopTask() }
    brain.resume()
    if route == "stop" { try brain.stopTask() }
    if route == "typed" { try await brain.submit("Check the draft") }
    try await brain.reassess()
    try await brain.reassess()
    #expect(wire.captures == (route.hasPrefix("stop") ? 0 : 1))
    #expect(wire.sent.filter { $0["type"] as? String == "response.create" }.count == (route == "typed" ? 1 : 0))
    if route == "quiet" {
        #expect(brain.idle)
        #expect(try await brain.wake("Check READY"))
        #expect(wire.captures == 2)
    }
}

// MARK: A spoken request Live never handed over (live run 6ecd51d9)

// At 7244 s Live delegated with nothing said. At 9002 s a spoken request was fully
// transcribed, no delegation followed, and at 9082 s the voice said it had entered
// and verified the code. Nothing had run. The words must reach the desktop assistant
// once, the voice's own claim must not be shown as a result, and the next turn must work.
@MainActor @Test func aSpokenRequestLiveNeverHandedOverIsHandedOverOnce() async throws {
    let rig = Rig()
    var shown = [String]()
    rig.brain.onVoiceReply = { shown.append($0) }
    rig.emit(#"{"type":"session.started"}"#)
    await rig.until { rig.fake.captures == 1 }
    // The unsolicited delegation: voice output with no user words, then a response that tries to act.
    rig.emit(#"{"type":"session.output_transcript.delta","delta":"Please copy the reference code into the answer box."}"#)
    rig.delegated("ghost")
    rig.created("ghost")
    try rig.act("ghost-act")
    rig.completed("ghost")
    await rig.drain()
    #expect(rig.executed.isEmpty && rig.retirements.count == 1)
    // The spoken request, complete, with no delegation.
    rig.heard(" Use the current worksheet. Copy the reference code exactly into the answer field by typing it once.")
    rig.heard(" The field already has focus; verify the answer, then tell me you are done.")
    await rig.drain()
    rig.emit(#"{"type":"session.output_transcript.delta","delta":"Done. I entered LIME-872 and verified it."}"#)
    await rig.drain()
    // The claim has nothing behind it, so the app does not show it.
    #expect(!shown.contains { $0.contains("verified") })
    #expect(!rig.brain.idle)       // A watch may not wake into the middle of this.
    let before = rig.creates, shots = rig.fake.captures
    rig.clock.advance(.seconds(3))
    await rig.drain()
    #expect(rig.creates == before)
    rig.clock.advance(.seconds(1))
    await rig.until { rig.creates > before }
    try #require(rig.creates == before + 1)
    #expect(rig.fake.captures == shots + 1)          // With a fresh screenshot.
    let texts = rig.fake.sent.compactMap { $0["item"] as? Object }.compactMap { $0["content"] as? [Object] }
        .flatMap { $0 }.compactMap { $0["text"] as? String }
    let note = try #require(texts.last { $0.contains("Copy the reference code exactly") })
    #expect(note.contains("then tell me you are done") && note.contains("nothing has been done"))
    let audit = rig.fake.rows.filter { $0["type"] as? String == "voice_handoff" }
    #expect(audit.count == 1 && audit.first?["direct_reply"] as? Bool == true)
    #expect(rig.fake.rows.filter { $0["type"] as? String == "voice_reply_withheld" }.count == 1)
    #expect(rig.brain.currentRequest.contains("Copy the reference code exactly"))
    // Live delegates Tandem's own create. The work runs once and its answer is the result.
    rig.delegated("handed")
    rig.created("handed")
    try rig.act("real")
    await rig.until { rig.executed.count == 1 }
    rig.completed("handed")
    rig.created("handed-2")
    rig.reply("handed-2","LIME-872 is in the answer field.")
    await rig.drain()
    #expect(rig.executed.count == 1 && rig.answers == ["LIME-872 is in the answer field."])
    // Live then delegates the same words late. That response has no request left and runs nothing.
    rig.delegated("late")
    rig.created("late")
    try rig.act("duplicate")
    rig.completed("late")
    await rig.drain()
    #expect(rig.executed.count == 1 && rig.retirements.count == 2)
    rig.clock.advance(.seconds(30))
    await rig.drain()
    #expect(rig.fake.rows.filter { $0["type"] as? String == "voice_handoff" }.count == 1)
    // The next turn, spoken and delegated the normal way: no handoff and one action.
    let normal = rig.creates
    rig.heard(" Now clear the answer field.")
    rig.delegated("next")
    rig.emit(#"{"type":"session.output_transcript.delta","delta":"Clearing it now."}"#)
    rig.created("next")
    try rig.act("clear")
    await rig.until { rig.executed.count == 2 }
    rig.completed("next")
    rig.created("next-2")
    rig.reply("next-2","The answer field is empty.")
    await rig.drain()
    rig.clock.advance(.seconds(30))
    await rig.drain()
    #expect(rig.executed.count == 2 && rig.answers.last == "The answer field is empty.")
    #expect(rig.creates == normal + 1)               // Only the create that follows the tool result.
    #expect(!shown.contains { $0.contains("verified") })
    #expect(rig.fake.rows.filter { $0["type"] as? String == "voice_handoff" }.count == 1)
    #expect(rig.brain.idle)
    await rig.finish()
}

// Words that Live neither answers nor delegates are handed over too. A typed request,
// a takeover or Stop inside the quiet window cancels the handoff, so nothing is sent twice.
@MainActor @Test(arguments:["silent","typed","takeover","stop"]) func theHandoffWaitsAndYields(route: String) async throws {
    let rig = Rig()
    rig.emit(#"{"type":"session.started"}"#)
    await rig.until { rig.fake.captures == 1 }
    rig.heard(" Open the sample worksheet.")
    await rig.drain()
    let before = rig.creates
    switch route {
    case "typed": try await rig.brain.submit("Close the sample worksheet")
    case "takeover": try rig.brain.pause()
    case "stop": rig.brain.close()
    default: break
    }
    rig.clock.advance(.seconds(4))
    await rig.drain()
    rig.clock.advance(.seconds(30))
    await rig.drain()
    let handoffs = rig.fake.rows.filter { $0["type"] as? String == "voice_handoff" }
    switch route {
    case "silent":
        #expect(handoffs.count == 1 && handoffs.first?["direct_reply"] as? Bool == false && rig.creates == before + 1)
    case "typed":
        #expect(handoffs.isEmpty && rig.creates == before + 1 && rig.brain.currentRequest == "Close the sample worksheet")
    case "takeover":
        // The words are kept as the paused request and go out with the recheck, as before.
        #expect(handoffs.isEmpty && rig.creates == before)
        rig.brain.resume()
        try await rig.brain.reassess()
        #expect(rig.creates == before + 1 && (rig.notes.last?["previous_request"] as? String)?.contains("Open the sample worksheet.") == true)
    default:
        #expect(handoffs.isEmpty && rig.creates == before)
    }
    await rig.finish()
}

// After a declined review the model said, accurately, that nothing
// was sent. Tandem counted the declined action as a failed one, rejected the report and asked for
// another response, and the voice announced retries. A declined review ran nothing, so the
// report ends the turn. A look afterwards changes nothing about that.
@MainActor @Test(arguments:[false,true]) func aDeclinedReviewEndsItsTurnOnTheReport(look: Bool) async throws {
    let rig = Rig()
    let brain = rig.brain!
    var unsent = [Bool]()
    rig.allow = false
    brain.onAnswer = { [unowned rig] in rig.answers.append($0); unsent.append(brain.answeredDeclined) }
    func sent(_ id: String) -> Bool { rig.fake.sent.contains { ($0["item"] as? Object)?["call_id"] as? String == id } }
    try await brain.submit("Send the sample")
    rig.created("first")
    try rig.act("send",review:true)
    await rig.until { sent("send") }
    try #require(rig.approvals == 1 && brain.refusedCurrent && rig.executed.isEmpty)
    rig.completed("first")
    if look {
        rig.created("check")
        rig.emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"look","call_id":"peek","arguments":"{}"}}"#)
        await rig.until { sent("peek") }
        rig.completed("check")
    }
    await rig.drain()
    let creates = rig.creates
    rig.created("report")
    rig.reply("report","Nothing was sent.")
    await rig.drain()
    #expect(rig.answers == ["Nothing was sent."] && unsent == [true])
    #expect(rig.creates == creates && rig.executed.isEmpty && rig.approvals == 1)
    #expect(!rig.fake.rows.contains { $0["type"] as? String == "completion_rejected" })
    // The next request is an ordinary one, and its answer is the model's own.
    try await brain.submit("What happened?")
    rig.created("next")
    rig.reply("next","You declined it.")
    await rig.drain()
    #expect(rig.answers.last == "You declined it." && unsent == [true,false] && rig.executed.isEmpty)
    await rig.finish()
}

// The screen is changing throughout. A turn whose only action was declined still ends on its
// report. An action that did run, before the declined one or after it, keeps its completion check.
@MainActor @Test(arguments:["declinedOnly","ranBefore","ranAfter"])
func onlyWorkThatRanIsCheckedAfterADecline(order: String) async throws {
    let fake = Playback()
    var answers = [String](), unsent = [Bool](), ran = 0, asked = 0, marks = 0
    var brain: LiveBrain!
    brain = LiveBrain(transport:fake,log:fake,settle:{ false },capture:fake.shot,
                      execute:{ _,_ in ran += 1; return BatchResult([.ok]) },confirm:{ _ in asked += 1; return false })
    brain.onAnswer = { answers.append($0); unsent.append(brain.answeredDeclined) }
    let live = brain!
    let run = Task { try await live.run {} }
    defer { fake.close(); live.close(); run.cancel() }
    func emit(_ event: Object) throws { fake.stream.yield(try JSONSerialization.data(withJSONObject:event)) }
    func drain() async throws {
        marks += 1
        let mark = "test.decline\(marks)"
        try emit(["type":mark])
        for _ in 0..<5000 where !fake.rows.contains(where:{ $0["type"] as? String == mark }) { await Task.yield() }
        for _ in 0..<200 { await Task.yield() }
    }
    func act(_ id: String, review: Bool) async throws {
        try emit(["type":"response.created","response":["id":id]])
        fake.stream.yield(try playbackAction(id,frame:"f_\(fake.captures)",review:review))
        for _ in 0..<5000 where !fake.sent.contains(where:{ ($0["item"] as? Object)?["call_id"] as? String == id }) { await Task.yield() }
        try emit(["type":"response.completed","response":["id":id]])
        try await drain()
    }
    func report(_ id: String, _ text: String) async throws {
        try emit(["type":"response.created","response":["id":id]])
        try emit(["type":"response.output_text.done","text":text])
        try emit(["type":"response.completed","response":["id":id]])
        try await drain()
    }
    var rejected: Int { fake.rows.filter { $0["type"] as? String == "completion_rejected" }.count }
    try await live.submit("Draft the sample and send it")
    if order == "ranBefore" { try await act("draft",review:false) }
    try await act("send",review:true)
    try #require(asked == 1 && live.refusedCurrent)
    if order == "ranAfter" { try await act("note",review:false) }
    try await report("report","Nothing was sent.")
    if order == "declinedOnly" {
        #expect(rejected == 0 && answers == ["Nothing was sent."] && unsent == [true] && ran == 0)
    } else {
        #expect(rejected == 1 && answers.isEmpty && ran == 1)
        try await report("again","The draft is typed. Nothing was sent.")
        // The No still stands either way, so the app reports the declined action itself.
        #expect(rejected == 1 && answers == ["The draft is typed. Nothing was sent."] && unsent == [true])
    }
    #expect(asked == 1)
}

// A Yes counts toward finishing a declined goal only when every command of the approved action
// ran. One command done and one skipped reports the review and no completed action.
@MainActor @Test(arguments:["all","partial","none"])
func anApprovedActionReportsOnlyWhenAllOfItRan(ran: String) async throws {
    let results: [CommandResult] = ran == "all" ? [.ok,.ok] : ran == "partial" ? [.ok,.skipped] : [.skipped,.skipped]
    let fake = Playback()
    var reviews = 0, complete = 0
    let live = LiveBrain(transport:fake,log:fake,settle:{ false },capture:fake.shot,
                         execute:{ _,_ in BatchResult(results) },confirm:{ _ in true })
    live.onApprovedReview = { reviews += 1 }
    live.onApprovedEffect = { complete += 1 }
    let run = Task { try await live.run {} }
    defer { fake.close(); live.close(); run.cancel() }
    fake.stream.yield(try JSONSerialization.data(withJSONObject:["type":"response.created","response":["id":"a"]]))
    let args = #"{"frame_id":"f_\#(fake.captures)","needs_confirmation":true,"commands":[{"do":"wait","ms":90},{"do":"click","x":52,"y":55}]}"#
    fake.stream.yield(try JSONSerialization.data(withJSONObject:["type":"response.output_item.done","response_id":"a",
        "item":["type":"function_call","name":"act","arguments":args,"call_id":"a"]]))
    for _ in 0..<5000 where !fake.sent.contains(where:{ ($0["item"] as? Object)?["call_id"] as? String == "a" }) { await Task.yield() }
    #expect(fake.rows.contains { $0["type"] as? String == "decision" && $0["allowed"] as? Bool == true })
    #expect(reviews == 1 && complete == (ran == "all" ? 1 : 0))
}

// Astra's late-turn trace: the voice claims "Done" 100 ms after the words, and only then do
// the delegation and its response appear. Neither is a result. The claim is never shown,
// in any arrival order, and later voice output of the same turn is not shown either.
@MainActor @Test(arguments:["voiceFirst","delegationFirst","responseFirst","staleTail"]) func aDelegationDoesNotVouchForTheVoice(order: String) async throws {
    let rig = Rig()
    var shown = [String]()
    rig.brain.onVoiceReply = { shown.append($0) }
    rig.emit(#"{"type":"session.started"}"#)
    await rig.until { rig.fake.captures == 1 }
    func claim() {
        for part in ["Done."," I entered"," LIME-872"," and verified it."] {
            rig.emit(#"{"type":"session.output_transcript.delta","delta":"\#(part)"}"#)
        }
    }
    rig.heard(" Copy the reference code exactly into the answer field by typing it once.")
    // Everything below is sent in one burst, so the reader is ahead of the consumer.
    switch order {
    case "voiceFirst": claim(); rig.delegated("slow"); rig.created("slow")
    case "delegationFirst": rig.delegated("slow"); claim(); rig.created("slow")
    case "responseFirst": rig.created("slow"); claim(); rig.delegated("slow")
    default:
        rig.emit(#"{"type":"session.output_transcript.delta","delta":"Done."}"#)
        rig.delegated("slow"); rig.created("slow")
        for part in [" I entered LIME-872"," and verified it."] { rig.emit(#"{"type":"session.output_transcript.delta","delta":"\#(part)"}"#) }
    }
    await rig.drain()
    #expect(shown.isEmpty && rig.answers.isEmpty && rig.executed.isEmpty)
    let creates = rig.creates
    rig.clock.advance(.seconds(30))
    await rig.drain()
    // The response exists, so Tandem does not hand the words over a second time.
    #expect(rig.creates == creates && !rig.fake.rows.contains { $0["type"] as? String == "voice_handoff" })
    // The work then runs, and only its answer is the result.
    try rig.act("real")
    await rig.until { rig.executed.count == 1 }
    rig.completed("slow")
    rig.created("slow-2")
    rig.emit(#"{"type":"session.output_transcript.delta","delta":"All done."}"#)
    rig.reply("slow-2","LIME-872 is in the answer field.")
    await rig.drain()
    #expect(shown.isEmpty && rig.executed.count == 1 && rig.answers == ["LIME-872 is in the answer field."])
    await rig.finish()
}

@MainActor @Test func f746HistoryLimit() async throws {
    let fake = Playback(), clock = ManualClock()
    let loop = Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:fake)
    loop.clock = clock
    loop.tasksEnabled = true
    var attempts = 0
    let run = Task {
        try await loop.sustain(renew:true) { seed in
            attempts += 1
            if seed == nil { throw Failure("Backend response input history is limited to 128 items and 4194304 UTF-8 bytes per session.") }
            return "resumed"
        }
    }
    for _ in 0..<5000 where !clock.waiting(in:.seconds(1)) { await Task.yield() }
    clock.advance(.seconds(1))
    do { let verdict = try await run.value; #expect(verdict == "resumed") }
    catch { print("HISTORY attempts=\(attempts) error=\(error)"); Issue.record("Session lost") }
}

// A person can speak after seeing the draft, before the next call asks to send.
// The old reply is still in flight even though the executor is between calls.
@MainActor @Test(arguments:[" Cancel"," Wait, change the recipient"," . "], [false,true])
func speechBetweenDraftAndSendRevokesTheOldReview(delta: String, acknowledges: Bool) async throws {
    let rig = Rig()
    rig.brain.onSpeechInterruption = { true }
    rig.emit(#"{"type":"session.started"}"#)
    rig.heard("Send Jo: Good morning")
    if acknowledges {
        await rig.drain()
        rig.emit(#"{"type":"session.output_transcript.delta","delta":"Got it"}"#)
        await rig.drain()
    }
    rig.delegated("draft")
    rig.created("draft")
    try rig.act("type")
    await rig.until { rig.creates == 1 }
    rig.completed("draft")
    rig.created("review")
    await rig.drain()
    try #require(rig.executed.count == 1)
    rig.heard(delta)
    await rig.drain()
    try rig.act("send",review:true)
    rig.completed("review")
    await rig.drain()
    if delta == " . " {
        #expect(rig.approvals == 1 && rig.executed.count == 2)
    } else {
        #expect(rig.approvals == 0 && rig.executed.count == 1)
        await rig.quiet()
        #expect(rig.state.contains(delta.trimmingCharacters(in:.whitespaces)))
        rig.created("correction")
        rig.reply("correction","Nothing sent.")
        await rig.drain()
        #expect(rig.answers.last == "Nothing sent.")
    }
    await rig.finish()
}

@MainActor @Test func groupedClicksCannotGoThroughOneReview() async throws {
    let rig = Rig()
    try await rig.brain.submit("Send this message")
    rig.created("review")
    rig.emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"act","call_id":"mixed","arguments":"{\"frame_id\":\"f_1\",\"commands\":[{\"do\":\"click\",\"x\":1,\"y\":2},{\"do\":\"click\",\"x\":3,\"y\":4}],\"needs_confirmation\":true}"}}"#)
    await rig.until { rig.creates == 2 }
    #expect(rig.creates == 2 && rig.executed.isEmpty && rig.approvals == 0)
    await rig.finish()
}

@MainActor @Test func acknowledgementsCannotKeepDelayingDesktopWork() async throws {
    let rig = Rig()
    rig.emit(#"{"type":"session.started"}"#)
    await rig.until { rig.fake.captures == 1 }
    rig.heard("Open the report")
    await rig.drain()
    rig.clock.advance(.seconds(2))
    rig.heard(" from yesterday.")
    await rig.drain()
    let before = rig.creates
    for _ in 1...3 {
        rig.clock.advance(.seconds(1))
        rig.emit(#"{"type":"session.output_transcript.delta","delta":"Looking…"}"#)
        await rig.drain()
    }
    #expect(rig.creates == before)
    rig.clock.advance(.seconds(1))
    await rig.drain()
    #expect(rig.creates == before + 1)
    #expect(rig.brain.currentRequest.contains("from yesterday"))
    await rig.finish()
}

@MainActor @Test(arguments:[true,false])
func verifyTypedFieldBeforeFollowingClick(accepted: Bool) async throws {
    let sink = ClickSink()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{[screen]},front:{1},sendLike:{_ in false})
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    bridge.insertionCheck = { text in { accepted && text == "ABCD" } }
    let act = Act(frameID:"f",commands:[.type("ABCD"),.click(x:30,y:50,button:.left,count:1)])
    let result = await bridge.run(act)
    #expect(result.posted_characters == 4)
    #expect(result.results == (accepted ? [.ok,.ok] : [.failed,.skipped]))
    #expect(sink.events.contains { $0.kind == .mouseDown } == accepted)
}

@MainActor @Test func hoverCannotRedirectAnApprovedSubmission() async throws {
    let sink = ClickSink()
    let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    var draft = "Compare the listings."
    let bridge = ToolBridge(executor:TandemInput.Executor(testSink:sink),layout:{[screen]},front:{1},
        validate:{ if $0.kind == .mouseMove { draft = "Different draft" } })
    bridge.assistantComposer = { _ in .init(destination:"Codex",text:draft,assistant:true) }
    bridge.record(id:"f",mapping:Mapping(shotW:100,shotH:100,display:screen))
    let act = Act(frameID:"f",commands:[.click(x:30,y:50,button:.left,count:1)])
    #expect(await bridge.review(act,inspectMessage:true) { _,_ in true } == .approved)
    let result = await bridge.run(act,confirmed:true)
    #expect(result.results == [.stale])
    #expect(sink.events.map(\.kind) == [.mouseMove])
    #expect(bridge.executor.activations == 0)
}

@Test func reviewModesAreMutuallyExclusive() throws {
    func mode(_ flags:String) throws -> Act.ReviewMode? {
        let json = #"{"frame_id":"f","commands":[{"do":"key","chord":"return"}],"# + flags + "}"
        return try JSONDecoder().decode(Act.self,from:Data(json.utf8)).review
    }
    #expect(try mode(#""review":"routine_send""#) == .routine_send)
    #expect(try mode(#""review":"explicit""#) == .explicit)
    #expect(try mode(#""review":"explicit","routine_send":true"#) == .explicit)
    #expect(try mode(#""review":"routine_send","needs_confirmation":true"#) == .explicit)
    #expect(try mode(#""review":"other""#) == .explicit)
    #expect(try mode(#""needs_confirmation":true"#) == .unclassified)
    #expect(try mode(#""needs_confirmation":false"#) == nil)
}

@MainActor @Test(arguments:["routine_send","explicit"])
func aDraftMustExistBeforeItsSendIsReviewed(mode:String) async throws {
    let rig = Rig()
    try await rig.brain.submit("Send this message")
    rig.created("review")
    rig.emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"act","call_id":"combined","arguments":"{\"frame_id\":\"f_1\",\"commands\":[{\"do\":\"type\",\"text\":\"hello\"},{\"do\":\"key\",\"chord\":\"return\"}],\"review\":\"\#(mode)\"}"}}"#)
    await rig.until { rig.creates == 2 }
    #expect(rig.creates == 2 && rig.executed.isEmpty && rig.approvals == 0)
    let result = rig.fake.sent.compactMap { $0["item"] as? Object }.last { $0["call_id"] as? String == "combined" }
    let text = (result?["output"] as? [Object])?.first?["text"] as? String
    #expect(text?.contains("Draft first") == true)
    await rig.finish()
}

@Test func independentWorkCannotTurnAFailedSubmissionIntoSuccess() {
    var p = Progress()
    let send = Act(frameID:"a",commands:[.key(["return"])])
    p.observe(BatchResult([.failed]),act:send,frame:"b",stable:true,approved:true)
    let open = Act(frameID:"b",commands:[.openApp("Browser")])
    #expect(p.refusal(open) == nil)
    p.observe(BatchResult([.ok]),act:open,frame:"c",stable:true)
    #expect(p.problem != nil)
}

@MainActor @Test func priorDeliveryStaysSearchableOutsideNewRequestContext() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-past-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true)
    try store.remember("Prefer short replies",origin:.user,session:"earlier")
    let old = try #require(store.begin("Send Robin the muffin PDF request",session:"earlier"))
    store.finish(old,reason:.success,summary:"Sent the muffin request")
    let loop = Loop(executor:TandemInput.Executor(testSink:ClickSink()),log:Playback())
    loop.memory = store
    let backend = try #require((loop.configuration["delegation"] as? Object)?["responses"] as? Object)
    let text = try #require(backend["instructions"] as? String)
    #expect(text.contains("Prefer short replies"))
    #expect(!text.contains("muffin"))
    let found = MemoryTools(store:store,session:"now").handle("recall",arguments:#"{"query":"muffin","history":true}"#)
    let task = try #require((found["tasks"] as? [Object])?.first)
    #expect(task["id"] as? String == old)
    #expect(task["summary"] as? String == "Sent the muffin request")
    #expect(found["authority"] as? String == "none")
}
