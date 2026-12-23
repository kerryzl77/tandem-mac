import AppKit
import TandemCore
import TandemInput
import TandemLive

struct WindowHistory {
    var prior: Set<Int>
    var owned = Set<Int>()
    mutating func claim(id: Int, observedNew: Bool) -> Bool {
        guard !prior.contains(id), observedNew || owned.contains(id) else { return false }
        owned.insert(id)
        return true
    }
}

/// Keep the starting browser state outside the user's request and model context.
@MainActor final class Browser {
    private var original: [pid_t: [AXUIElement]] = [:]
    private var history = WindowHistory(prior: [])
    private var owned: [(NSRunningApplication, AXUIElement, Int)] = []
    private var bundles: [String:String] = [:]
    private(set) var preparedID: Int?
    private(set) var choices: [String] = []
    private var isolated: [String:NSRunningApplication] = [:]
    private var locations: [String:URL] = [:]
    private var launched = Set<String>()
    private var opening = false
    private var pendingPrivate: Set<Int>?
    private var menu = false
    private var shortcutPID: pid_t?
    private var activeID: Int?
    private(set) var ids = Set<Int>()
    private(set) var violation: String?
    private(set) var selected: NSRunningApplication?

    static func privateShortcut(_ command: Command?) -> Bool {
        guard case .key(let keys) = command, keys.last == "n" else { return false }
        return Set(keys.dropLast()) == ["cmd","shift"]
    }

    func record() throws {
        let urls = NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "https://example.org")!)
        let windows = CGWindowListCopyWindowInfo(.optionAll, 0) as? [Object] ?? []
        history.prior = Set(windows.compactMap { $0[kCGWindowNumber as String] as? Int })
        for url in urls {
            guard let id = Bundle(url: url)?.bundleIdentifier else { continue }
            locations[id] = url
            if id == "com.google.Chrome" { bundles["chrome"] = id }
            for name in [url.deletingPathExtension().lastPathComponent, id] { bundles[name.lowercased()] = id }
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) where app.activationPolicy == .regular {
                let ax = application(app.processIdentifier)
                guard let list = ax.value("AXWindows") as? [AXUIElement] else { throw Failure("Browser baseline unavailable") }
                original[app.processIdentifier] = list
            }
        }
    }

    func prepare() async throws {
        try record()
        let id = "com.apple.Safari"
        guard let url = locations[id] else { throw Failure("Safari unavailable") }
        let app: NSRunningApplication
        if let existing = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first(where: { $0.activationPolicy == .regular }) {
            app = existing
        } else {
            app = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            try await pause(700)
        }
        let ax = application(app.processIdentifier)
        guard !Eval.permissionPrompt(), ax.menu("New Private Window")?.press() == true else {
            throw Failure("Cannot create private start window")
        }
        launched.insert(id)
        for _ in 0..<70 {
            try await pause(120)
            if Eval.permissionPrompt() { throw Failure("Permission required") }
            guard let window = ax.window, window.isPrivate,
                  original[app.processIdentifier]?.contains(window) != true else { continue }
            if !app.isActive { app.activate(); continue }
            observe()
            if let number = window.visibleID(pid: app.processIdentifier), ids.contains(number) {
                preparedID = number
                return
            }
        }
        throw Failure("New private front window not verified")
    }

    // Never activate the user's running Chromium profile. A selected alternate
    // browser gets a dedicated instance with an empty per-run data directory.
    static func isolatedArguments(directory: URL) -> [String] {
        ["--incognito","--no-first-run","--no-default-browser-check",
         "--user-data-dir=" + directory.path, "about:blank"]
    }

    func pin(_ name: String) throws -> NSRunningApplication? {
        guard let bundle = bundles[name.lowercased()] else { try fail("Unknown browser") }
        guard bundle != "com.apple.Safari" else { return nil }
        guard let app = isolated[bundle], app.isActive else { try fail("Missing isolated browser") }
        return app
    }

    func prepareChrome() throws {
        try record()
        let id = "com.google.Chrome"
        try prepareAlternate(id)
        launched.insert(id)
        observe()
        guard let selected, selected == isolated[id], let number = ids.first else {
            throw Failure("No isolated front window")
        }
        preparedID = number
    }

    private func prepareAlternate(_ bundle: String) throws {
        if let app = isolated[bundle], !app.isTerminated {
            app.activate()
        } else {
            guard let url = locations[bundle], let executable = Bundle(url:url)?.executableURL else {
                try fail("Browser executable unavailable")
            }
            let root = URL(fileURLWithPath: "logs/browser-profiles", isDirectory:true).appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions:0o700])
            let process = Process()
            process.executableURL = executable
            process.arguments = Self.isolatedArguments(directory:root)
            process.environment = ProcessInfo.processInfo.environment.filter { $0.key != "OPENAI_API_KEY" }
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            for _ in 0..<60 {
                if let app = NSRunningApplication(processIdentifier:process.processIdentifier),
                   app.bundleIdentifier == bundle, app.activationPolicy == .regular {
                    isolated[bundle] = app
                    app.activate()
                    break
                }
                if !process.isRunning || Eval.permissionPrompt() { break }
                Thread.sleep(forTimeInterval:0.1)
            }
        }
        for _ in 0..<60 {
            guard let app = isolated[bundle], !app.isTerminated, !Eval.permissionPrompt() else { break }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
               application(app.processIdentifier).window != nil { return }
            Thread.sleep(forTimeInterval:0.1)
        }
        try fail("Isolated browser unavailable")
    }

    func isPrivate(_ app: NSRunningApplication, _ window: AXUIElement) -> Bool {
        window.isPrivate || (isolated[app.bundleIdentifier ?? ""] == app && ids.contains(window.visibleID(pid:app.processIdentifier) ?? -1))
    }

    private func fail(_ reason: String) throws -> Never {
        violation = reason
        throw Failure(reason)
    }

    func observe() {
        guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
              bundles.values.contains(id), let w = application(app.processIdentifier).window,
              let number = w.visibleID(pid: app.processIdentifier),
              original[app.processIdentifier]?.contains(w) != true,
              history.claim(id: number, observedNew: opening || launched.contains(id)) else { return }
        if !owned.contains(where: { $0.2 == number }) { owned.append((app,w,number)) }
        if w.isPrivate || (isolated[id] == app && !owned.contains(where: { $0.0 == app && $0.2 != number })) {
            ids.insert(number)
            selected = app
        }
    }

    static func declineButton(_ title: String) -> Bool {
        ["Don’t Allow", "Don't Allow", "Deny", "Block"].contains(title)
    }

    static func dismissalFirst(_ commands: [Command?]) -> Bool {
        var dismissing = false
        for command in commands {
            switch command {
            case .wait: continue
            case .click(_,_,.left,1), .key(["escape"]): dismissing = true
            case .scroll where dismissing: continue
            default: return false
            }
        }
        return dismissing
    }

    // A site permission sheet can temporarily replace the focused AX window.
    // Only allow dismissal on a verified child of an owned private window.
    private func siteSheet(_ app: NSRunningApplication) -> (Int, AXUIElement)? {
        let ax = application(app.processIdentifier)
        for (owner, window, number) in owned where owner == app && ids.contains(number) {
            guard let sheet = window.children.first(where: { $0.role == "AXSheet" }),
                  ax.window == window || ax.window == sheet || ax.focus?.element("AXWindow") == sheet,
                  let cancel = sheet.element("AXCancelButton"), Self.declineButton(cancel.title) else { continue }
            return (number, cancel)
        }
        return nil
    }

    func check(_ act: Act, spec: Spec) throws {
        if let violation { throw Failure(violation) }
        observe()
        opening = false
        pendingPrivate = nil
        menu = false
        shortcutPID = nil
        activeID = nil
        for command in act.commands {
            switch command {
            case .wait: continue
            case .openApp(let name):
                choices.append(name)
                guard let bundle = bundles[name.lowercased()] else { try fail("Unverified browser launch") }
                if bundle == "com.google.Chrome" || bundle == "org.chromium.Chromium" {
                    try prepareAlternate(bundle)
                }
                launched.insert(bundle)
            default:
                guard let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
                      bundles.values.contains(bundle),
                      !(bundle == "com.google.Chrome" && original[app.processIdentifier] != nil)
                else { try fail("No eligible browser in front") }
                if let (number, _) = siteSheet(app) {
                    // A scroll may follow dismissal, subject to the usual
                    // private focus and hit checks when the event is posted.
                    guard Self.dismissalFirst(act.commands) else {
                        try fail("Only dismissal of the site request is permitted")
                    }
                    activeID = number
                    continue
                }
                guard let w = application(app.processIdentifier).window,
                      original[app.processIdentifier]?.contains(w) != true,
                      let visible = w.visibleID(pid:app.processIdentifier),
                      history.owned.contains(visible) else { try fail("Protected existing window") }
                if Self.privateShortcut(command), act.commands.count == 1 {
                    opening = true
                    shortcutPID = app.processIdentifier
                    continue
                }
                if case .click = command, act.commands.count == 1,
                   !isPrivate(app,w) {
                    menu = true
                    shortcutPID = app.processIdentifier
                    continue
                }
                guard let window = application(app.processIdentifier).window, isPrivate(app,window),
                      let number = window.visibleID(pid: app.processIdentifier), ids.contains(number)
                else { try fail("Web input attempted without a new private window") }
                activeID = number
            }
        }
    }

    static func newPrivateTarget(_ id: Int, before: Set<Int>, verified: Set<Int>) -> Bool {
        verified.contains(id) && !before.contains(id)
    }

    func validate(_ event: OSEvent) throws {
        if let shortcutPID {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == shortcutPID else {
                try fail("Browser focus changed")
            }
            if menu, event.kind != .mouseUp {
                var element: AXUIElement?
                guard let x = event.x, let y = event.y,
                      AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(x),Float(y),&element) == .success,
                      let element, (element.role == "AXMenuBarItem" && element.title == "File") ||
                      (element.role == "AXMenuItem" && ["New Private Window","New Incognito Window"].contains(element.title))
                else { try fail("Web click attempted without a new private window") }
                if element.role == "AXMenuItem" { opening = true }
            }
            return
        }
        // A private-window chord can be followed by typing in the same batch.
        // Release its keys, then require a *new* verified private window in
        // the same process. A slow transition is a recoverable failed command.
        if let before = pendingPrivate {
            guard let selected, selected.isActive else { try fail("Browser focus changed") }
            if event.kind == .keyUp { return }
            let ax = application(selected.processIdentifier)
            observe()
            guard let w = ax.window, let id = w.visibleID(pid:selected.processIdentifier),
                  isPrivate(selected,w), Self.newPrivateTarget(id, before:before, verified:ids) else {
                throw Failure("New private window not ready. Inspect the latest frame.")
            }
            activeID = id
            pendingPrivate = nil
        }
        if let selected, selected.isActive, let (id, cancel) = siteSheet(selected), activeID == id {
            if event.key == "escape" { return }
            if event.kind == .scroll { throw Failure("Site request still closing. Check the latest frame.") }
            var target: AXUIElement?
            guard let x = event.x, let y = event.y,
                  AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(x),Float(y),&target) == .success,
                  target == cancel else { try fail("Site permission target is not the decline button") }
            return
        }
        guard let id = activeID, let selected, selected.isActive,
              let window = application(selected.processIdentifier).window, isPrivate(selected,window),
              window.visibleID(pid: selected.processIdentifier) == id else { try fail("Private focus lost") }
        if event.kind == .keyDown, event.key == "n", event.flags == Keys.flags(for:["cmd","shift"]) {
            pendingPrivate = ids
        }
        if let x = event.x, let y = event.y {
            let hit = NSWindow.windowNumber(at: Displays.toAppKit(CGPoint(x:x,y:y)), belowWindowWithWindowNumber:0)
            guard hit == id else { try fail("Pointer outside private window") }
        }
    }

    func cleanup() async throws {
        observe()
        defer {
            for app in isolated.values where !app.isTerminated && application(app.processIdentifier).windows.isEmpty {
                app.terminate()
            }
        }
        for (app, saved, number) in owned.reversed() where !app.isTerminated {
            if app.isActive, ids.contains(number),
               let sheet = saved.children.first(where: { $0.role == "AXSheet" }),
               let cancel = sheet.element("AXCancelButton"), Self.declineButton(cancel.title), cancel.press() {
                try await pause(850)
            }
            let ax = application(app.processIdentifier)
            guard let window = ax.windows.first(where: { $0 == saved || $0.visibleID(pid: app.processIdentifier) == number })
            else {
                if (CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(number)) as? [Object])?.isEmpty == true { continue }
                throw Failure("Owned window temporarily unavailable")
            }
            guard original[app.processIdentifier]?.contains(window) != true,
                  isPrivate(app,window) || ["Start Page","New Tab","Untitled",""].contains(window.title) else {
                throw Failure("Unexpected browser content during cleanup")
            }
            if window.value("AXFullScreen") as? Bool == true {
                guard AXUIElementSetAttributeValue(window,"AXFullScreen" as CFString,kCFBooleanFalse) == .success
                else { throw Failure("Could not restore own full-screen window") }
                try await pause(1600)
            }
            guard let restored = ax.windows.first(where: { $0 == window || $0.visibleID(pid: app.processIdentifier) == number }),
                  restored.element("AXCloseButton")?.press() == true else { throw Failure("No owned window close button") }
            for _ in 0..<25 where ax.windows.contains(restored) { try await pause(100) }
            guard !ax.windows.contains(restored) else { throw Failure("Owned browser window still open") }
        }
    }
}
