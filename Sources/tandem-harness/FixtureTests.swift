import AppKit
import TandemCore
import TandemInput

/// This runs in a different process from the fixture. Verify the app's
/// receipts, not merely the events the executor intended to post.
@MainActor
final class FixtureTests {
    typealias Object = [String: Any]
    let pid: pid_t
    let log: URL
    let input: TandemInput.Executor
    var window = 0
    var targets: [String: [Int]] = [:]
    var mapping: Mapping!
    var bridge: ToolBridge!
    var sequence = 0
    var beforeEvent: ((OSEvent) throws -> Void)?

    init(pid: pid_t, log: URL) throws {
        self.pid = pid
        self.log = log
        self.input = try TandemInput.Executor(target: pid)
    }

    private func latest(_ kind: String) throws -> Object? {
        let lines = try Data(contentsOf: log).split(separator: 10)
        for line in lines.reversed() {
            if let row = try? JSONSerialization.jsonObject(with: line) as? Object,
               row["type"] as? String == "fixture." + kind { return row }
        }
        return nil
    }

    private func guardTarget(_ point: CGPoint? = nil) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let frame = mapping?.display,
              let owner = NSRunningApplication(processIdentifier: pid),
              owner.executableURL?.lastPathComponent == "tandem-fixture"
        else { throw CheckFailure("Fixture is not frontmost") }
        if let p = point {
            guard frame.contains(p.x, p.y),
                  NSWindow.windowNumber(at: Displays.toAppKit(p), belowWindowWithWindowNumber: 0) == window
            else { throw CheckFailure("Target is outside or covered by another window") }
        }
    }

    private func prepare() async throws {
        for _ in 0..<100 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, try latest("ready") != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let info = try latest("ready"), info["pid"] as? pid_t == pid,
              let window = info["window"] as? Int, let targets = info["targets"] as? [String: [Int]]
        else { throw CheckFailure("Invalid fixture receipt") }
        // The fixture can write its ready line before WindowServer has
        // published the window. Wait for matching ownership and geometry.
        var owned: Object?
        for _ in 0..<100 {
            let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(window)) as? [Object]
            if let match = windows?.first, match[kCGWindowOwnerPID as String] as? pid_t == pid,
               match[kCGWindowIsOnscreen as String] as? Bool == true {
                owned = match
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let owned, let bounds = owned[kCGWindowBounds as String] as? [String: CGFloat],
              let x = bounds["X"], let y = bounds["Y"], let w = bounds["Width"], let h = bounds["Height"],
              let scale = info["scale"] as? Double
        else { throw CheckFailure("Missing fixture window or receipt") }
        self.window = window
        self.targets = targets
        mapping = Mapping(shotW: Int(w * scale), shotH: Int(h * scale),
            display: DisplayGeometry(id: CGMainDisplayID(), x: x, y: y, widthPt: w, heightPt: h, scale: scale))
        try guardTarget()
        bridge = ToolBridge(executor: input, validate: { [unowned self] event in
            try beforeEvent?(event)
            if let x = event.x, let y = event.y { try guardTarget(CGPoint(x: x, y: y)) }
            else { try guardTarget() }
        })
        print("Fixture PID \(pid), \(scale)x, \(mapping.shotW) × \(mapping.shotH)")
    }

    private func target(_ name: String, scroll: Bool = false) throws -> Object {
        guard let xy = targets[name], xy.count == 2 else { throw CheckFailure("Missing \(name)") }
        let scale = mapping.display.scale
        var command: Object = ["do": scroll ? "scroll" : "click",
                               "x": Int(Double(xy[0]) * scale), "y": Int(Double(xy[1]) * scale)]
        if scroll { command["dy"] = 480 }
        return command
    }

    private func batch(_ commands: [Object]) async throws -> BatchResult {
        sequence += 1
        let id = "f_\(sequence)"
        bridge.record(id: id, mapping: mapping)
        let data = try JSONSerialization.data(withJSONObject: ["frame_id": id, "commands": commands])
        return await bridge.run(try JSONDecoder().decode(Act.self, from: data))
    }

    private func success(_ commands: [Object]) async throws {
        let result = try await batch(commands)
        guard result.results == Array(repeating: .ok, count: commands.count) else {
            throw CheckFailure("Batch \(sequence): \(result)")
        }
        try await Task.sleep(for: .milliseconds(125))
    }

    func run() async throws {
        try await prepare()
        for name in ["large", "medium", "small"] {
            try await success([target(name)])
            let event = try latest("click")
            guard event?["button"] as? String == name, let error = event?["error_pt"] as? Double, error <= 2
            else { throw CheckFailure("\(name) button: \(String(describing: event))") }
            print("PASS \(name) click, error \(error) pt")
        }
        var expected = ""
        for text in ["Tandem ", "café naïve ", "中文"] {
            var commands: [Object] = []
            if expected.isEmpty { commands.append(try target("field")) }
            commands.append(["do": "type", "text": text])
            try await success(commands)
            expected += text
            let got = try latest("field")?["text"] as? String
            guard got == expected else { throw CheckFailure("Expected \(expected), received \(got ?? "nothing")") }
            print("PASS field \(expected)")
        }
        try await success([target("area"), ["do": "type", "text": "First"], ["do": "key", "chord": "return"]])
        try await success([["do": "type", "text": "Second 👩🏽‍💻"]])
        let area = try latest("area")?["text"] as? String
        guard area == "First\nSecond 👩🏽‍💻" else { throw CheckFailure("Multiline value: \(area ?? "nothing")") }
        print("PASS multiline, Return and emoji")
        guard let first = try latest("scroll")?["row"] as? Int else { throw CheckFailure("No first row") }
        try await success([target("list", scroll: true)])
        guard let last = try latest("scroll")?["row"] as? Int, last != first
        else { throw CheckFailure("Scroll did not change row \(first)") }
        print("PASS scroll, row \(first) -> \(last)")
        try await takeover()
        try await paste()
        try await escape()
        try await textEdit()
    }

    // Test stimuli intentionally have no Tandem tag. They travel through
    // Quartz and the real tap, independently of the executor's event sink.
    private func takeover() async throws {
        let before = input.postedCount
        let stimulus = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(80))
            let p = CGPoint(x: mapping.display.x + 100, y: mapping.display.y + 70)
            try guardTarget(p)
            guard let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                     mouseCursorPosition: p, mouseButton: .left)
            else { throw CheckFailure("Cannot create untagged mouse move") }
            move.setIntegerValueField(.eventSourceUserData, value: 0)
            move.post(tap: .cghidEventTap)
        }
        let result = try await batch([["do": "wait", "ms": 400], try target("small"), ["do": "type", "text": "blocked"]])
        try await stimulus.value
        guard result.results == [.interrupted, .interrupted, .interrupted], before == input.postedCount
        else { throw CheckFailure("Takeover: \(result)") }
        print("PASS takeover, 3 interrupted/user_input, 0 events posted by batch")
    }

    // Long text and paragraphs go in as a real paste. It uses the clipboard of the machine, so only a hosted one runs this.
    private func paste() async throws {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else { return print("SKIP paste, hosted machine only") }
        let board = NSPasteboard.general, marker = "clipboard of the user"
        func clipboardIsBack() throws {
            guard board.string(forType: .string) == marker else { throw CheckFailure("Clipboard: \(board.string(forType: .string) ?? "empty")") }
        }
        let text = String(repeating: "The sky was blue. ", count: 6) + "\n\nNine birds went to sleep."
        board.clearContents()
        board.setString(marker, forType: .string)
        var typed = input.postedCharacters
        try await success([target("area"), ["do": "key", "chord": "cmd+a"], ["do": "type", "text": text]])
        guard input.postedCharacters - typed == text.count else {
            throw CheckFailure("Paste counted \(input.postedCharacters - typed) of \(text.count) characters")
        }
        guard try latest("area")?["text"] as? String == text else { throw CheckFailure("Pasted: \(try latest("area") ?? [:])") }
        try clipboardIsBack()
        print("PASS paste, two paragraphs arrived once, \(text.count) characters counted once, clipboard back")

        // The user moves the mouse as soon as the paste is out. The Return behind it must not run.
        typed = input.postedCharacters
        let posted = input.postedCount
        var moved = false
        beforeEvent = { [unowned self] event in
            guard !moved, event.kind == .keyUp, event.key == "v" else { return }
            moved = true
            let p = CGPoint(x: mapping.display.x + 100, y: mapping.display.y + 70)
            try guardTarget(p)
            guard let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)
            else { throw CheckFailure("Cannot create untagged mouse move") }
            move.setIntegerValueField(.eventSourceUserData, value: 0)
            move.post(tap: .cghidEventTap)
        }
        defer { beforeEvent = nil }
        let result = try await batch([["do": "type", "text": text], ["do": "key", "chord": "return"]])
        let events = input.postedCount - posted
        try await success([["do": "wait", "ms": 125]])
        guard moved, result.results.count == 2, result.results[1] == .interrupted, input.postedCharacters - typed == text.count, events <= 4,
              input.postedCount - posted == events, input.heldCount == 0
        else { throw CheckFailure("Cut-off paste: \(result), counted \(input.postedCharacters - typed) of \(text.count), \(events) events") }
        // The app reads the clipboard after the cut. It must find the draft there, never the user's earlier copy.
        var shown = ""
        for _ in 0..<3 where shown != text + text {
            shown = try latest("area")?["text"] as? String ?? ""
            if shown != text + text { try await success([["do": "wait", "ms": 20]]) }
        }
        guard shown == text + text else { throw CheckFailure("After the cut the field reads: \(shown.dropFirst(text.count))") }
        try await success([["do": "wait", "ms": 700]])
        try clipboardIsBack()
        print("PASS cut-off paste \(result.results[0].status), arrived whole, no Return, \(events) events, counted once, clipboard back")
    }

    private func escape() async throws {
        try await success([target("field")])
        let before = input.postedCount
        let stimulus = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(75))
            guard input.postedCount > before else { throw CheckFailure("Long type never started") }
            let start = ProcessInfo.processInfo.systemUptime
            for _ in 0..<2 {
                try guardTarget()
                for down in [true, false] {
                    guard let key = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down)
                    else { throw CheckFailure("Cannot create Escape") }
                    key.flags = []
                    key.setIntegerValueField(.eventSourceUserData, value: 0)
                    key.post(tap: .cghidEventTap)
                }
                try await Task.sleep(for: .milliseconds(4))
            }
            return start
        }
        // The bridge pastes a text this long in one step. Keystrokes in progress are what Escape must cut off here.
        let whole = 12000, typed = input.postedCharacters
        var cutOff = false
        do {
            try await input.execute(.type(String(repeating: "a", count: whole)), mapping: mapping, ticket: input.generation,
                                    validate: { [unowned self] _ in try guardTarget() })
        } catch { cutOff = error as? InputFailure == .interrupted }
        let ended = ProcessInfo.processInfo.systemUptime
        let start = try await stimulus.value
        for _ in 0..<50 where input.stopReason == nil { try await Task.sleep(for: .milliseconds(1)) }
        let elapsed = (ended - start) * 1000
        let stopped = (ProcessInfo.processInfo.systemUptime - start) * 1000
        let final = input.postedCount
        try await Task.sleep(for: .milliseconds(70))
        guard cutOff, input.postedCharacters > typed, input.postedCharacters - typed < whole, input.stopReason == "Esc pressed twice",
              elapsed >= 0, elapsed <= 50, stopped <= 50, input.heldCount == 0, final == input.postedCount
        else { throw CheckFailure("Esc: cut off \(cutOff) after \(input.postedCharacters - typed) characters, cancel \(elapsed) ms, stop \(stopped) ms, reason \(input.stopReason ?? "none")") }
        print("PASS Esc twice, type cancelled in \(elapsed) ms, stop observed by \(stopped) ms, \(final-before) type events, 0 held")
    }

    private func textEdit() async throws {
        // Esc permanently stopped the previous executor. Use a fresh
        // session for the isolated launch test. Never quit a user's process.
        let bundle = "com.apple.TextEdit"
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).map(\.processIdentifier)
        let isolated = try TandemInput.Executor(newApplicationInstance: true)
        let launcher = ToolBridge(executor: isolated)
        launcher.record(id: "launch", mapping: mapping)
        let result = await launcher.run(Act(frameID: "launch", commands: [.openApp("TextEdit")]))
        guard let app = isolated.openedApplication, app.bundleIdentifier == bundle,
              app.executableURL?.lastPathComponent == "TextEdit", !existing.contains(app.processIdentifier)
        else { throw CheckFailure("No isolated TextEdit process. Existing instances untouched. \(result)") }
        let launchedPID = app.processIdentifier
        for _ in 0..<100 where !app.isFinishedLaunching { try await Task.sleep(for: .milliseconds(15)) }
        let activated = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        guard app.terminate() else { throw CheckFailure("Cannot quit test TextEdit") }
        for _ in 0..<250 where kill(launchedPID, 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        let closed = kill(launchedPID, 0) == -1 && errno == ESRCH
        guard closed, activated, result.results == [.ok] else {
            throw CheckFailure("TextEdit PID \(launchedPID) front=\(activated), closed=\(closed), \(result)")
        }
        print("PASS TextEdit PID \(launchedPID) frontmost then closed without editing")
    }
}
