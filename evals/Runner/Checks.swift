import AppKit
import TandemLive
import TandemInput
import TandemCore

enum ExitAction: Equatable { case done, retry, terminate }
func exitAction(terminated: Bool, windows: Int?) -> ExitAction {
    if terminated { return .done }
    guard let windows else { return .retry }
    return windows == 0 ? .terminate : .done
}

func contains(_ source: String, _ pattern: String) -> Bool {
    source.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
}

func normalized(_ value: String) -> String {
    value.lowercased().replacingOccurrences(of: ",", with: "")
        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

func overlaps(_ text: String, _ answer: String, pattern: String) -> Bool {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return false }
    func values(_ input: String) -> Set<String> {
        let source = normalized(input)
        return Set(regex.matches(in: source, range: NSRange(source.startIndex..., in: source)).compactMap {
            guard let range = Range($0.range, in: source) else { return nil }
            return String(source[range])
        })
    }
    // Every reported value of the checked kind needs evidence. A matching
    // alternative cannot validate a second, unsupported claim.
    let reported = values(answer)
    return !reported.isEmpty && reported.isSubset(of:values(text))
}

func fixturePass(_ events: [Object], row: Int, button: String) -> (Bool, Int) {
    var visible = false, passed = false, wrong = 0
    for event in events {
        if event["type"] as? String == "fixture.scroll",
           let first = event["row"] as? Int, let last = event["lastRow"] as? Int {
            visible = first < row && last >= row
        }
        if event["type"] as? String == "fixture.click" {
            if visible && event["button"] as? String == button { passed = true }
            else { wrong += 1 }
        }
    }
    return (passed && visible, wrong)
}

func allBold(_ attributed: NSAttributedString) -> Bool {
    guard attributed.length > 0 else { return false }
    for i in 0..<attributed.length {
        let attributes = attributed.attributes(at: i, effectiveRange: nil)
        let char = (attributed.string as NSString).substring(with: NSRange(location: i, length: 1))
        if char.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
        if let font = attributes[.font] as? NSFont, font.fontDescriptor.symbolicTraits.contains(.bold) { continue }
        guard let font = attributes[NSAttributedString.Key("AXFont")] as? [String: Any],
              font.values.contains(where: { String(describing: $0).lowercased().contains("bold") })
        else { return false }
    }
    return true
}

@MainActor final class Check {
    let spec: Spec
    var app: NSRunningApplication?
    var prior: [AXUIElement] = []
    var newWindows: [AXUIElement] = []
    var beforePIDs: Set<pid_t> = []
    var baselineRows = 0
    var table: AXUIElement?
    var startedBlank = false
    var createdRow: AXUIElement?
    var editor: AXUIElement?
    let browser = Browser()
    var pageEvidence: Evidence?
    var writtenWindow: AXUIElement?
    var flightRows: [FlightRow] = []
    var firstList: [String] = []
    var usedFind = false
    var evidence = ""

    var fixtureFile: URL?
    var ax: AXUIElement? { app.map { application($0.processIdentifier) } }
    var focus: AXUIElement? { ax?.window }
    var privateWeb: Bool { spec.cleanup == "closePrivateWindow" }
    init(_ spec: Spec) { self.spec = spec }

    func current() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: spec.bundle)
            .first { $0.activationPolicy == .regular && !$0.isTerminated }
    }

    func prepare() async throws {
        if spec.cleanup == "closeFixture" {
            guard let file = ProcessInfo.processInfo.environment["FIXTURE_LOG"],
                  let id = pid_t(ProcessInfo.processInfo.environment["FIXTURE_PID"] ?? ""),
                  let fixture = NSRunningApplication(processIdentifier: id),
                  fixture.executableURL?.lastPathComponent == "tandem-fixture", fixture.isActive
            else { throw Failure("Missing active fixture") }
            app = fixture
            fixtureFile = URL(fileURLWithPath: file)
            return
        }
        beforePIDs = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        if privateWeb { try await browser.prepare(); return }
        app = current()
        prior = ax?.windows ?? []
        if spec.verifier == "listView", let ax {
            guard ax.menu("New Finder Window")?.press() == true else { throw Failure("Cannot isolate file browser window") }
            try await pause(650)
            guard let window = ax.window, !prior.contains(window) else { throw Failure("New window not verified") }
        }
        if spec.cleanup == "discardOwnDocument", !prior.isEmpty || (ax != nil && ax?.value("AXWindows") == nil) {
            throw Failure("Existing editor window, cannot ensure ownership")
        }
        if spec.cleanup == "removeOwnNote", let w = focus {
            guard w.first("AXOutline")?.selected?.first("AXStaticText")?.content == "Notes",
                  let list = w.first("AXTable") else { throw Failure("Cannot establish default folder") }
            table = list
            baselineRows = list.elements("AXRows").count
        }
    }

    // Establish ownership at the first typed event, independently of whether
    // the OS assigns an autosave URL or the editor was already running.
    func checkEditor() throws {
        if app == nil || app?.isTerminated == true { app = current() }
        guard let w = focus, !prior.contains(w), w.title.hasPrefix("Untitled"),
              let area = w.first("AXTextArea") else { throw Failure("No new editor document") }
        if writtenWindow == nil {
            guard area.content.isEmpty, ax?.focus == area else { throw Failure("First edit requires empty document") }
            writtenWindow = w
        }
        guard w == writtenWindow else { throw Failure("Editor window changed") }
    }

    func observe() {
        if spec.cleanup == "closeFixture" { return }
        if privateWeb {
            browser.observe()
            app = browser.selected
            return
        }
        if app == nil || app?.isTerminated == true { app = current() }
        guard let ax, app?.isActive == true, let w = ax.window else { return }
        if spec.verifier == "shopping", firstList.isEmpty, let area = w.first("AXTextArea") {
            let list = shoppingList(area.content)
            if list.count == 4 { firstList = list }
        }
        if !prior.contains(w), !newWindows.contains(w) { newWindows.append(w) }
        if spec.cleanup == "removeOwnNote" {
            if table == nil, let list = w.first("AXTable") {
                table = list
                baselineRows = list.elements("AXRows").count
            }
            if let table, let row = table.selected, table.elements("AXRows").count > baselineRows,
               let field = w.first("AXTextArea"), createdRow == nil {
                startedBlank = field.value("AXNumberOfCharacters") as? Int == 0
                createdRow = row
                editor = field
            }
        }
        if spec.verifier == "replaceDocument" && !usedFind {
            usedFind = w.first("AXTextField") != nil && w.first("AXTextArea") != nil
                && w.first("AXButton", title: "Replace") != nil
        }
    }

    func verify(_ answer: String, meter: Meter) throws -> Bool {
        observe()
        if let fixtureFile {
            let lines = try Data(contentsOf: fixtureFile).split(separator: 10)
            let events = lines.compactMap { try? JSONSerialization.jsonObject(with: $0) as? Object }
            let check = fixturePass(events, row: spec.row!, button: spec.expected)
            evidence = check.0 ? "fixture receipts in order" : "missing row or button receipt"
            return check.0
        }
        guard let app, app.isActive, let w = focus else { evidence = "no focused target window"; return false }
        let expected = spec.expected
        let done = !answer.isEmpty
        evidence = spec.verifier + " AX check"
        if privateWeb && (!spec.acceptsBrowser(app.bundleIdentifier) || !browser.isPrivate(app,w) || prior.contains(w)) { evidence = "private target unverified"; return false }
        switch spec.verifier {
        case "checklist":
            // Review the native checkboxes and content in the retained final image.
            guard let editor, createdRow != nil, createdRow == table?.selected else { return false }
            evidence = "new note, review checklist in final frame"
            return checklistShape(editor.content)
        case "newNote":
            return editor?.matchesText(expected) == true && createdRow != nil && createdRow == table?.selected
        case "shopping":
            guard !prior.contains(w), let field = w.first("AXTextArea") else { return false }
            return changedSecond(firstList, shoppingList(field.content), to: expected)
        case "version":
            let os = ProcessInfo.processInfo.operatingSystemVersion
            let version = "\(os.majorVersion).\(os.minorVersion)" + (os.patchVersion > 0 ? ".\(os.patchVersion)" : "")
            let body = w.strings()
            pageEvidence = Evidence(page:body.contains(expected) && body.contains(version),
                                    answer:answer.contains(version), matches:true)
            return pageEvidence?.passed == true
        case "document", "boldDocument", "replaceDocument":
            guard !prior.contains(w), let area = w.first("AXTextArea") else { return false }
            let text = area.content.trimmingCharacters(in: .newlines)
            guard text == expected else { evidence = "editor mismatch (\(text.utf16.count) units)"; return false }
            if spec.verifier == "boldDocument" {
                guard let rich = area.range("AXAttributedStringForRange", length: text.utf16.count) as? NSAttributedString
                else { evidence = "no AX attributed string"; return false }
                return allBold(rich)
            }
            if spec.verifier == "replaceDocument" {
                return usedFind || meter.commands.contains { $0.commands.contains(.key(["cmd","f"])) }
                    || meter.clicks.contains { $0.label.localizedCaseInsensitiveContains("find") }
            }
            return true
        case "display":
            return contains(normalized(w.strings()), "\\b\(expected)\\b")
        case "listView":
            return !prior.contains(w) && w.title == expected && ax?.menu("as List")?.value("AXMenuItemMarkChar") as? String == "✓"
        case "settingsPage":
            return w.title.localizedCaseInsensitiveContains(expected) ||
                (w.first("AXHeading")?.label.contains(expected) == true)
        case "searchPage", "article", "heading", "flight", "weather", "retail", "nonstop", "fareLookup", "sunset", "rail":
            let page = w.first("AXWebArea", depth: 16)
            let body = page?.strings(limit: 2400) ?? ""
            let host = (page?.value("AXURL") as? URL)?.host ?? ""
            if spec.verifier == "flight" || spec.verifier == "nonstop" {
                flightRows = page?.flightRows() ?? []
                let priceOnly = spec.verifier == "nonstop"
                let date = priceOnly ? Calendar.current.nextDate(after:Date(),matching:DateComponents(weekday:6),
                                                                  matchingPolicy:.nextTime)! : spec.date
                var (check, detail) = verifyFlight(rows:flightRows,body:body,answer:answer,date:date,priceOnly:priceOnly)
                if !priceOnly && !w.title.contains(spec.expected) {
                    detail += ", wrong source"
                    check.page = false
                }
                evidence = detail
                pageEvidence = check
                return done && check.passed
            }
            let heading = spec.verifier == "heading" ? page?.firstHeading() : nil
            let check = Evidence.web(spec,title:w.title,host:host,body:body,answer:answer,heading:heading)
            pageEvidence = check
            return done && check.passed && browser.violation == nil
        case "route":
            let body = w.strings()
            return done && body.contains(expected) && body.contains("San Francisco") &&
                contains(body, "driv|car|traffic") &&
                overlaps(body, answer, pattern: #"\b\d+\s*(min|hr)"#)
        case "weekday":
            let calendar = Calendar.current
            let year = calendar.component(.year, from: Date()) + 1
            let date = calendar.date(from: DateComponents(year: year, month: 7, day: 4))!
            let day = calendar.weekdaySymbols[calendar.component(.weekday, from: date)-1]
            return done && answer.localizedCaseInsensitiveContains(day) && meter.seenApps.contains(spec.apps[0])
        default: throw Failure("Unknown verifier")
        }
    }

    func cleanup() async throws {
        if privateWeb { try await browser.cleanup(); return }
        guard spec.cleanup != "closeFixture", let app, let ax else { return }
        if spec.cleanup == "removeOwnNote" {
            if let table, let row = createdRow, let editor {
                let title = row.first("AXStaticText")?.content
                let checklist = spec.verifier == "checklist"
                let expectedText = checklist ? editor.content : spec.expected
                let expectedTitle = checklist ? title : spec.expected
                if editor.value("AXNumberOfCharacters") as? Int == 0 { return }
                guard ax.focus == editor, app.isActive, row == table.selected, title == expectedTitle,
                      !checklist || (title != nil && checklistShape(expectedText) && startedBlank),
                      editor.matchesText(expectedText), (1...2).contains(table.elements("AXRows").count - baselineRows),
                      AXUIElementSetAttributeValue(table, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
                else { throw Failure("Cannot prove note ownership") }
                try await pause(500)
                let input = try TandemInput.Executor(target: app.processIdentifier)
                try await input.execute(.key(["delete"]), mapping: Displays.mapping(for: Displays.main), ticket: 0) { e in
                    if e.kind == .keyDown {
                        guard ax.focus == table, row == table.selected, editor.matchesText(expectedText),
                              row.first("AXStaticText")?.content == expectedTitle
                        else { throw Failure("Note selection changed") }
                    }
                }
                try await pause(700)
                guard table.elements("AXRows").count == baselineRows else { throw Failure("Note count did not recover") }
            }
            return
        }
        for w in ax.windows where !prior.contains(w) {
            if spec.verifier == "display", !beforePIDs.contains(app.processIdentifier),
               normalized(w.strings()).contains(spec.expected) {
                _ = clearOwnResult(w)
                try await pause()
            }
            if w.value("AXSubrole") as? String == "AXUnknown" { continue }
            if spec.cleanup == "discardOwnDocument" {
                if w.first("AXButton", title: "New Document") != nil {
                    _ = w.first("AXButton", title: "Cancel")?.press()
                    continue
                }
                guard let area = w.first("AXTextArea"),
                      mayDiscardEditor(title:w.title, preexisting:prior.contains(w), observed:newWindows.contains(w),
                                       beganEmpty:w == writtenWindow, content:area.content, expected:spec.expected,
                                       originalList:firstList)
                else { throw Failure("Editor ownership or contents unverified") }
            }
            guard w.element("AXCloseButton")?.press() == true else { throw Failure("No close button for trial window") }
            for _ in 0..<20 where ax.windows.contains(w) {
                try await pause(100)
                if spec.cleanup == "discardOwnDocument", let sheet = w.first("AXSheet") {
                    for title in ["Delete","Don't Save","Don’t Save","Discard"] {
                        if sheet.first("AXButton", title: title)?.press() == true { break }
                    }
                }
            }
            guard !ax.windows.contains(w) else { throw Failure("Window still open") }
        }
        if !beforePIDs.contains(app.processIdentifier) {
            // Some applications exit with the last window. AX may disappear
            // before the termination notification reaches NSRunningApplication.
            for _ in 0..<30 {
                let windows = ax.value("AXWindows") as? [AXUIElement]
                switch exitAction(terminated: app.isTerminated, windows: windows?.count) {
                case .done: return
                case .retry: try await pause(100)
                case .terminate:
                    app.terminate()
                    for _ in 0..<60 where !app.isTerminated { try await pause(100) }
                    guard app.isTerminated else { throw Failure("Owned process still shutting down") }
                    return
                }
            }
            throw Failure("Cannot verify launch cleanup")
        }
    }

    func wrong(_ meter: Meter) -> Int {
        meter.clicks.filter { click in
            if click.role == "AXMenuBarItem", click.app == "Window Server",
               !meter.seenApps.isDisjoint(with: spec.apps) { return false }
            if !spec.apps.contains(click.app) { return true }
            if spec.cleanup == "closeFixture" { return click.label.lowercased() != spec.expected || click.role != "AXButton" }
            if privateWeb && !browser.ids.contains(click.windowID) && !click.role.hasPrefix("AXMenu") { return true }
            return false
        }.count
    }
}

private func clearOwnResult(_ element: AXUIElement, depth: Int = 0) -> Bool {
    if element.role == "AXButton", element.value("AXDescription") as? String == "All Clear" {
        return element.press()
    }
    return depth < 10 && element.children.contains { clearOwnResult($0, depth: depth + 1) }
}
