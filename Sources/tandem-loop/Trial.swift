import AppKit
import TandemSession
import TandemInput
import TandemCore
import TandemLive

/// Opt-in measurement guard. No tool calls are generated here.
@MainActor final class Trial: Boundary {
    let log: any SessionLog
    var executor: TandemInput.Executor!
    var pid: pid_t?
    var isolated = false
    var context = "Only the fixture is visible. Other windows are blacked out."
    var rect: CGRect = .zero
    var region: CGRect {
        if pid == nil { return editorRegion }
        return (try? checkPoint(CGPoint(x: rect.midX, y: rect.midY))) == nil ? .zero : rect
    }
    var window = 0

    init(_ name: String, log: any SessionLog) throws {
        self.log = log
        if ["notes", "textedit", "stop", "safari"].contains(name) {
            mode = name
            isolated = name == "stop" || name == "textedit"
            context = """
            Privacy mask: the display is black until a new item is ready.
            Open the requested app first. Work only in new items.
            """
            if name == "safari" {
                context += """

                Use cmd+shift+n alone for a new private window. In the address bar search at
                https://duckduckgo.com/?q= followed by the requested query using + between words.
                Preserve case. Press return.
                """
            } else {
                context += """

                If the screen is black after opening the app, use cmd+n alone for a new note
                or document. Inspect it before typing. Type only the requested literal text,
                in lowercase without punctuation.
                """
            }
            return
        }
        guard let id = pid_t(name), id > 0,
              NSRunningApplication(processIdentifier: id)?.executableURL?.lastPathComponent == "tandem-fixture",
              let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [Object],
              let row = rows.first(where: { $0[kCGWindowOwnerPID as String] as? pid_t == id &&
                  $0[kCGWindowName as String] as? String == "Tandem Fixture" }),
              let number = row[kCGWindowNumber as String] as? Int,
              let bounds = row[kCGWindowBounds as String] as? [String: CGFloat],
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary)
        else { throw Failure("Expected a visible fixture PID") }
        pid = id
        self.rect = rect
        window = number
        try checkPoint(CGPoint(x: rect.midX, y: rect.midY))
    }

    func check(_ act: Act) throws {
        if pid == nil { try checkApp(act); return }
        for command in act.commands {
            switch command {
            case .scroll, .click(_, _, .left, 1), .wait: break
            default: throw Failure("Only fixture clicks or scrolls allowed")
            }
        }
    }

    func checkPoint(_ point: CGPoint) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw Failure("Fixture is not frontmost") }
        guard rect.contains(point),
              NSWindow.windowNumber(at: Displays.toAppKit(point), belowWindowWithWindowNumber: 0) == window
        else { throw Failure("Target outside fixture or covered") }
    }

    func validate(_ event: OSEvent) throws {
        if pid == nil { try validateApp(event); return }
        guard let x = event.x, let y = event.y else { throw Failure("Unexpected input") }
        try checkPoint(CGPoint(x: x, y: y))
    }

    var mode = ""
    private let existing = NSWorkspace.shared.runningApplications.map(\.processIdentifier)
    private var table: AXUIElement?
    private var rowCount = 0
    private var createdCount = 0
    private var newRow: AXUIElement?
    private var didCreate = false
    var target: AXUIElement?
    var owner: AXUIElement?
    var field: AXUIElement?
    var prior: [AXUIElement] = []
    var wrote = false
    var submitted = false
    var injected = false
    var postsAtMove = 0
    var expected: String {
        switch mode {
        case "notes": return "hello"
        case "safari": return "https://duckduckgo.com/?q=flights+to+Tokyo"
        default: return "the quick brown fox"
        }
    }
    var appName: String { isolated ? "TextEdit" : mode == "notes" ? "Notes" : "Safari" }
    var front: Bool {
        guard let app = executor.openedApplication else { return false }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
    }
    var editorRegion: CGRect {
        guard front, let owner, owner == target?.window else { return .zero }
        if mode == "safari" {
            guard submitted, isSearch, let frame = owner.frame else { return .zero }
            // Suppress toolbar, bookmarks, start pages and suggestion lists.
            return frame.insetBy(dx: 16, dy: 110)
        }
        guard let field, field == target?.focus, let value = field.trialText,
              value.isEmpty || value.lowercased() == expected, let frame = field.frame else { return .zero }
        return frame.intersection(owner.frame ?? .zero)
    }

    func checkApp(_ act: Act) throws {
        guard executor.generation == 0 else { throw Failure("User input") }
        if executor.openedApplication == nil {
            guard act.commands == [.openApp(appName)] else { throw Failure("Use open_app with \(appName) alone") }
            return
        }
        guard front, let target else { throw Failure("Expected frontmost trial application") }
        if act.commands.count == 1, case .wait = act.commands[0] { return }
        guard let owner else {
            let keys = mode == "safari" ? ["cmd", "shift", "n"] : ["cmd", "n"]
            guard act.commands == [.key(keys)] else { throw Failure("Create the new item in a separate batch") }
            guard let windows = target.attribute("AXWindows") as? [AXUIElement] else { throw Failure("Could not verify current windows") }
            if mode == "notes" {
                guard !didCreate, let window = target.window,
                      let folder = window.find("AXOutline")?.selected?.find("AXStaticText"),
                      folder.text == "Notes",
                      let list = window.find("AXTable"), let count = list.rowCount
                else { throw Failure("Expected the default Notes folder and a visible list") }
                rowCount = count
                table = list
            }
            prior = windows
            return
        }
        guard owner == target.window else { throw Failure("Target changed") }
        if mode == "safari" {
            guard (owner.attribute("AXTitle") as? String)?.contains("Private") == true else { throw Failure("Private window required") }
            let address = Command.key(["cmd", "l"]), enter = Command.key(["return"])
            var commands = act.commands
            if commands.first == address && !wrote { commands.removeFirst() }
            if !wrote && commands.first == .type(expected) { commands.removeFirst() }
            else if !wrote && !commands.isEmpty { throw Failure("Use the specified public search URL only") }
            guard !submitted, commands.isEmpty || commands == [enter] else { throw Failure("Search only") }
        } else {
            guard mode != "notes" || ownsNote else { throw Failure("Lost new note") }
            guard !wrote, field == target.focus, field?.trialText == "", act.commands == [.type(expected)]
            else { throw Failure("Type exactly \(expected) in the new empty editor only") }
        }
    }

    func validateApp(_ event: OSEvent) throws {
        guard front, let target, event.x == nil else { throw Failure("Trial focus changed") }
        if let owner {
            guard owner == target.window else { throw Failure("New window lost focus") }
            if mode == "safari" {
                if event.text != nil || event.key == "return" && event.kind == .keyDown {
                    guard let focus = target.focus, ["AXTextField", "AXComboBox"].contains(focus.role)
                    else { throw Failure("Address bar required") }
                    if event.key == "return" && focus.text != expected { throw Failure("Unexpected address") }
                }
            } else if field != target.focus { throw Failure("Lost editor") }
        }
    }

    func observed(_ act: Act, _ result: BatchResult) async throws {
        guard pid == nil, result.results.allSatisfy({ $0 == .ok }), let app = executor.openedApplication,
              front else { return }
        guard mode == "safari" || !existing.contains(app.processIdentifier) else { throw Failure("Existing instance") }
        if target == nil {
            target = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(target!, 0.6)
            log.write("local", ["type": "opened", "pid": app.processIdentifier, "app": appName])
        }
        guard let target else { return }
        if mode == "stop", !injected, target.focus?.role == "AXTextArea" {
            guard let rect = target.window?.frame else { throw Failure("No open TextEdit window") }
            let p = CGPoint(x: rect.midX, y: rect.midY)
            let n = NSWindow.windowNumber(at: Displays.toAppKit(p), belowWindowWithWindowNumber: 0)
            let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(n)) as? [Object]
            guard rows?.first?[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier,
                  let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                     mouseCursorPosition: p, mouseButton: .left)
            else { throw Failure("No safe point in TextEdit") }
            injected = true
            postsAtMove = executor.postedCount
            move.setIntegerValueField(.eventSourceUserData, value: 0)
            log.write("local", ["type": "untagged_move", "posts": executor.postedCount])
            move.post(tap: .cghidEventTap)
            return
        }
        if mode == "notes", act.commands == [.key(["cmd", "n"])] {
            didCreate = true
            guard let table, let total = table.rowCount, (1...2).contains(total - rowCount),
                  let row = table.selected, row.find("AXStaticText")?.text == "New Note",
                  target.focus?.role == "AXTextArea", target.focus?.trialText == "" else {
                throw Failure("New note was not identified")
            }
            newRow = row
            createdCount = total
        }
        if owner == nil, let window = target.window {
            if mode == "safari" {
                if act.commands == [.key(["cmd", "shift", "n"])], !prior.contains(window) {
                    owner = window
                }
            } else if isolated || act.commands == [.key(["cmd", "n"])] {
                if let focus = target.focus, focus.role == "AXTextArea", focus.trialText == "" {
                    owner = window
                    field = focus
                }
            }
        }
        if act.commands.contains(.type(expected)) { wrote = true }
        if act.commands.contains(.key(["return"])) { submitted = true }
        if mode == "safari", submitted {
            for _ in 0..<20 where !isSearch { try await Task.sleep(for: .milliseconds(150)) }
            try await Task.sleep(for: .milliseconds(650))
        }
        log.write("local", ["type": "observation", "owned": owner != nil,
                            "role": target.focus?.role ?? "", "verified": verified])
    }

    var isSearch: Bool {
        // Safari private windows omit AXDocument. The exact URL was
        // checked in the address bar immediately before Return.
        guard let title = owner?.attribute("AXTitle") as? String else { return false }
        return title.lowercased().contains("flights to tokyo") && title.contains("DuckDuckGo")
    }

    var verified: Bool {
        guard front, let owner, owner == target?.window, wrote else { return false }
        if mode == "safari" { return submitted && isSearch }
        if mode == "notes" {
            return ownsNote && field?.trialText == expected && field == target?.focus && field?.attribute("AXNumberOfCharacters") as? Int == 5
                && newRow?.find("AXStaticText")?.text == expected
        }
        return field == target?.focus && field?.trialText == expected
    }

    private var ownsNote: Bool {
        didCreate && newRow != nil && newRow == table?.selected && table?.rowCount == createdCount
    }

    func finish() async throws {
        guard pid == nil, let app = executor.openedApplication else { return }
        let pass = mode == "stop" ? injected && executor.stopReason != nil && executor.postedCount == postsAtMove && executor.heldCount == 0 : verified
        log.write("local", ["type": "verification", "task": mode, "pass": pass, "pid": app.processIdentifier])
        print("Verified \(mode) \(pass), PID \(app.processIdentifier)")
        if mode == "notes" {
            guard app.bundleIdentifier == "com.apple.Notes", !existing.contains(app.processIdentifier)
            else { throw Failure("Existing Notes instance") }
            if wrote {
                guard verified, let table, field?.trialText == expected, executor.generation == 0,
                      AXUIElementSetAttributeValue(table, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
                else { throw Failure("Cannot confirm trial note") }
                try await Task.sleep(for: .milliseconds(350))
                // Only the table's Delete removes the selected note. In the
                // editor the same key would remove a character instead.
                try await executor.execute(.key(["delete"]), mapping: Displays.mapping(for: Displays.main), ticket: 0) { event in
                    guard self.front, self.target?.window == self.owner else { throw Failure("Lost Notes window") }
                    if event.kind == .keyDown {
                        guard self.ownsNote, self.target?.focus == table, self.field?.trialText == self.expected,
                              self.newRow?.find("AXStaticText")?.text == self.expected
                        else { throw Failure("Lost trial row") }
                    }
                }
                try await Task.sleep(for: .milliseconds(650))
                guard table.rowCount == rowCount else { throw Failure("Check trial note removal") }
            }
            app.terminate()
            for _ in 0..<20 where !app.isTerminated { try await Task.sleep(for: .milliseconds(100)) }
            guard app.isTerminated else { throw Failure("Trial Notes still open") }
        } else if isolated {
            guard !existing.contains(app.processIdentifier), app.bundleIdentifier == "com.apple.TextEdit" else { throw Failure("Unexpected app") }
            if wrote, let owner, verified, let close = owner.element("AXCloseButton") {
                _ = AXUIElementPerformAction(close, kAXPressAction as CFString)
                for _ in 0..<20 where target?.windows.contains(owner) == true {
                    try await Task.sleep(for: .milliseconds(100))
                    _ = owner.press(["Delete", "Don’t Save", "Don't Save", "Discard"])
                }
            }
            app.terminate()
            for _ in 0..<25 where !app.isTerminated {
                try await Task.sleep(for: .milliseconds(100))
                if wrote, let owner, field?.trialText == expected {
                    _ = owner.press(["Delete", "Don’t Save", "Don't Save", "Discard"])
                }
            }
            guard app.isTerminated else { throw Failure("Trial TextEdit still open") }
        } else if let owner {
            guard front, owner == target?.window, executor.generation == 0 else { throw Failure("Cannot confirm ownership") }
            if mode == "safari" {
                guard !prior.contains(owner), let close = owner.element("AXCloseButton"),
                      AXUIElementPerformAction(close, kAXPressAction as CFString) == .success
                else { throw Failure("Cannot close trial window") }
                try await Task.sleep(for: .milliseconds(450))
                guard target?.windows.contains(owner) == false else { throw Failure("Safari window still open") }
            }
        }
        log.write("local", ["type": "cleanup", "task": mode])
        guard pass else { throw Failure("Trial verification failed") }
    }
}
