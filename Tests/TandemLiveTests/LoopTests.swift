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

@MainActor private final class Playback: Brain, SessionLog {
    let (events, stream) = AsyncStream<Data>.makeStream()
    var sent: [Object] = []
    var rows: [Object] = []
    var captures = 0
    func connect(key: String) async throws {}
    func send(_ event: Object) throws { sent.append(event) }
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
    #expect(plain.split(separator:"\n").count == 10)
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
    pixels[0...2] = [1, 2, 3]
    #expect(tracker.observe(pixels) == false)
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
    for term in ["1 to 3", "one click", "open_app", "waits", "return", "screen_changing"] {
        #expect(info.contains(term))
    }
    let schema = try #require(act["parameters"] as? Object)
    let fields = try #require(schema["properties"] as? Object)
    #expect(fields["needs_confirmation"] != nil)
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

@MainActor @Test func directVoiceAnswerAndTypedFollowUp() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in BatchResult([])},confirm:{_ in false})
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
    for _ in 0..<5000 where direct != "Direct reply" { await Task.yield() }
    try await brain.submit("follow-up")
    let remainder = #"""
    {"type":"session.delegation.created"}
    {"type":"session.output_transcript.delta","delta":"Working"}
    {"type":"response.output_text.done","text":"Answer"}
    {"type":"response.completed"}
    """#
    for line in remainder.split(separator:"\n") { fake.stream.yield(Data(line.utf8)) }
    fake.close()
    _ = try? await run.value
    #expect(direct == "Direct reply")
    #expect(answers == ["Answer"] && fake.captures == 2)
}

@MainActor @Test(arguments:[true,false]) func toolLimitResetsPerRequest(typed: Bool) async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,execute:{_,_ in BatchResult([])},confirm:{_ in false})
    func emit(_ line: String) { fake.stream.yield(Data(line.utf8)) }
    func look(_ id: Int) {
        emit(#"{"type":"response.output_item.done","item":{"type":"function_call","name":"look","call_id":"\#(id)","arguments":"{}"}}"#)
        emit(#"{"type":"response.completed"}"#)
    }
    var answers = [String]()
    brain.onAnswer = { answers.append($0) }
    emit(#"{"type":"session.started"}"#)
    for i in 1...48 { look(i) }
    emit(#"{"type":"response.output_text.done","text":"one"}"#)
    emit(#"{"type":"response.completed"}"#)
    let run = Task { try await brain.run {} }
    for _ in 0..<5000 where answers.isEmpty { await Task.yield() }
    #expect(answers == ["one"])
    if typed { try await brain.submit("follow-up") }
    else { emit(#"{"type":"session.input_transcript.delta","delta":"another"}"#) }
    look(1) // The previous turn's call ID is still a duplicate.
    for i in 49...96 { look(i) }
    emit(#"{"type":"session.input_transcript.delta","delta":"fragment"}"#)
    look(97)
    fake.close()
    do { _ = try await run.value; Issue.record("Expected limit") }
    catch { #expect(String(describing:error) == "Tool limit reached") }
    let results = fake.rows.filter { $0["type"] as? String == "result" }
    #expect(results.count == 96)
    #expect(results.last?["call_id"] as? String == "96")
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
    for i in 2...49 { fake.stream.yield(try playbackAction("stale\(i)",frame:"f_1")) }
    fake.close()
    do { _ = try await brain.run {}; Issue.record("Expected tool limit") }
    catch { #expect(String(describing:error) == "Tool limit reached") }
    let outputs = fake.sent.compactMap { $0["item"] as? Object }.compactMap { $0["output"] as? [Object] }
    let labels = try outputs.compactMap { try JSONSerialization.jsonObject(
        with: Data(($0.first?["text"] as? String ?? "{}").utf8)) as? Object }
    #expect(labels.filter { $0["reason"] as? String == "stale_frame" }.count == 47)
    #expect(fake.sent.filter { $0["type"] as? String == "response.create" }.count == 49)
    #expect(fake.captures == 2)
}

@MainActor @Test func quietRechecksConsumeBudgetBeforeCapture() async throws {
    let fake = Playback()
    let brain = LiveBrain(transport:fake,log:fake,capture:fake.shot,
                          execute:{ _,_ in BatchResult([]) },confirm:{ _ in false })
    try await brain.submit("Work")
    for _ in 1...48 {
        try brain.pause()
        brain.resume()
        try await brain.reassess()
    }
    try brain.pause()
    brain.resume()
    do { try await brain.reassess(); Issue.record("Recheck exceeded 48 calls") }
    catch { #expect(String(describing:error) == "Tool limit reached") }
    #expect(fake.captures == 49)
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
    #expect(fake.sent.contains { $0["type"] as? String == "response.cancel" && $0["response_id"] as? String == "old" })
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
    for _ in 0..<5000 where !fake.sent.contains(where:{ $0["type"] as? String == "response.cancel" }) {
        await Task.yield()
    }
    let cancel = try #require(fake.sent.first { $0["type"] as? String == "response.cancel" })
    let token = try #require(cancel["event_id"] as? String)
    emit(#"{"type":"error","error":{"client_event_id":"\#(token)","message":"response already finished"}}"#)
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
    try #require(fake.sent.contains { $0["type"] as? String == "response.cancel" })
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
    #expect(fake.sent.filter { $0["type"] as? String == "response.cancel" }.count == (interrupted ? 1 : 0))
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
    #expect(!fake.sent.contains { $0["type"] as? String == "response.cancel" && $0["response_id"] as? String == "fresh" })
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
    var cancelled: [String] {
        fake.sent.filter { $0["type"] as? String == "response.cancel" }.compactMap { $0["response_id"] as? String }
    }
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
    for part in ["interrupted","only if they ask","call stop","unclear, ask","new frame","No prior approval","Characters posted: 0"] {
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
    #expect(note["state"] as? String == "The user spoke and the action was interrupted. Characters posted: \(posted). The user's new request, in their words: “Use bold” Act on those words. Continue earlier work only if they ask for it. If they ask to stop, call stop. If they are unclear, ask. Check this new frame. No prior approval carries over.")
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
    // The whole session configuration at db33dfe.
    #expect(SHA256.hash(data:Data(off.utf8)).map { String(format:"%02x",$0) }.joined() == "c694a9c566444bff56ed315b2ae7b4412df67317059b042790f47a02148857c5")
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
