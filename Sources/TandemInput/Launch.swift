import AppKit

/// The launch callback can arrive before the window, or time out while an
/// existing process still claims the foreground. Poll independently of it.
struct LaunchState: Equatable {
    enum Action: Equatable { case open, activate, restore, wait, ready, timeout }
    var running = false
    var hidden = false
    var front = false
    var visible = false
    var minimized = false
    var responsive = true

    func next(expired: Bool, requested: Bool) -> Action {
        if expired { return .timeout }
        if !running { return requested ? .wait : .open }
        if hidden || !front { return .activate }
        if !responsive { return .wait }
        if visible { return .ready }
        if minimized { return .restore }
        return requested ? .wait : .open
    }

    // Cold document apps can wait on an out-of-process panel. Give a
    // newly started process a bounded grace period without reopening it.
    static func budget(cold: Bool) -> Duration { .seconds(cold ? 48 : 10) }

    var description: String {
        if !running { return "not running" }
        let window = visible ? "visible window" : minimized ? "minimized window" : "no visible window"
        return [hidden ? "hidden" : front ? "frontmost" : "in background",
                responsive ? window : "unresponsive, window unavailable"].joined(separator: ", ")
    }
}

@MainActor final class AppLaunch {
    private let workspace = NSWorkspace.shared
    private var opened: NSRunningApplication?
    private var requested = false
    private var error: String?
    private var minimizedWindow: AXUIElement?

    // The visible product can differ from the filename of the app hosting it.
    static func matches(_ name: String, bundleID: String) -> Bool {
        let components = bundleID.lowercased().split(separator: ".")
        let words = name.lowercased().split(whereSeparator: \.isWhitespace)
        guard components.count >= 3, (1...2).contains(words.count) else { return false }
        return components.suffix(words.count).elementsEqual(words)
    }

    func location(_ name: String) throws -> URL {
        let file = name.hasSuffix(".app") ? name : name + ".app"
        let paths = ["/System/Applications", "/System/Applications/Utilities", "/Applications",
                     "/System/Library/CoreServices",
                     FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        for path in paths {
            let url = URL(fileURLWithPath: path).appendingPathComponent(file)
            if Bundle(url: url)?.executableURL != nil { return url }
        }
        if let url = workspace.urlForApplication(withBundleIdentifier: name) { return url }
        if let app = workspace.runningApplications.first(where: { $0.localizedName == name }),
           let url = app.bundleURL { return url }
        let candidates = paths.flatMap {
            (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath:$0),
                    includingPropertiesForKeys:nil, options:.skipsHiddenFiles)) ?? []
        }.filter { url in
            guard url.pathExtension == "app", let bundle = Bundle(url:url),
                  let identifier = bundle.bundleIdentifier,
                  Self.matches(name,bundleID:identifier) else { return false }
            return bundle.executableURL != nil
        }
        return try Self.unique(candidates,name:name)
    }

    // The name can be the file's, the product's or the bundle's own.
    static func isInFront(_ name: String) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              let url = try? AppLaunch().location(name) else { return false }
        return Bundle(url:url)?.bundleIdentifier == front
    }

    static func unique(_ candidates: [URL], name: String) throws -> URL {
        if candidates.count == 1 { return candidates[0] }
        if candidates.count > 1 { throw InputFailure.unavailable("Several apps match this name.") }
        throw InputFailure.unavailable("Application not found: \(name)")
    }

    private func inspect(_ app: NSRunningApplication?) -> LaunchState {
        minimizedWindow = nil
        guard let app, !app.isTerminated else { return LaunchState() }
        let pid = app.processIdentifier
        var state = LaunchState(running: true, hidden: app.isHidden,
                                front: workspace.frontmostApplication?.processIdentifier == pid)
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 0.25)
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, name as CFString, &value) != .success { return nil }
            return value
        }
        guard let windows = attribute(ax, kAXWindowsAttribute) as? [AXUIElement] else {
            state.responsive = false
            return state
        }
        let onScreen = CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [[String: Any]] ?? []
        for window in windows where attribute(window, kAXRoleAttribute) as? String == kAXWindowRole {
            if attribute(window, kAXMinimizedAttribute) as? Bool == true {
                minimizedWindow = window
                state.minimized = true
                continue
            }
            guard let p = attribute(window, kAXPositionAttribute), let s = attribute(window, kAXSizeAttribute)
            else { continue }
            var origin = CGPoint.zero, size = CGSize.zero
            guard CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
                  AXValueGetValue(p as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(s as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 else { continue }
            let rect = CGRect(origin: origin, size: size)
            // Open panels may be hosted by a different process. Match
            // their actual on-screen bounds as well as ordinary PID windows.
            if onScreen.contains(where: { row in
                guard row[kCGWindowLayer as String] as? Int == 0,
                      let bounds = row[kCGWindowBounds as String] as? [String: CGFloat],
                      let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
                return frame.intersects(rect) && (row[kCGWindowOwnerPID as String] as? pid_t == pid ||
                    frame.integral == rect.integral)
            }) {
                state.visible = true
                break
            }
        }
        return state
    }

    func open(_ name: String, isolated: Bool, check: () throws -> Void) async throws -> NSRunningApplication {
        let url = try location(name)
        let id = Bundle(url: url)?.bundleIdentifier
        let start = ContinuousClock.now
        let cold = isolated || id.map { NSRunningApplication.runningApplications(withBundleIdentifier: $0).allSatisfy { $0.activationPolicy != .regular } } ?? true
        let deadline = start + LaunchState.budget(cold: cold)
        var nextActivation = start
        var last = LaunchState()
        while ContinuousClock.now < deadline {
            try check()
            var app = opened
            if !isolated, let id {
                let instances = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                    .filter { !$0.isTerminated && $0.activationPolicy == .regular }
                app = instances.first(where: \.isActive) ?? app ?? instances.first
            }
            last = inspect(app)
            try check()
            let action = last.next(expired: .now >= deadline, requested: requested)
            if action == .ready, let app, !app.isHidden, !app.isTerminated,
               workspace.frontmostApplication?.processIdentifier == app.processIdentifier { return app }
            if action == .timeout { break }
            if action == .restore, let window = minimizedWindow {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            }
            if action == .activate, let app, ContinuousClock.now >= nextActivation {
                if app.isHidden { app.unhide() }
                app.activate()
                nextActivation = .now + .milliseconds(600)
            }
            if !requested && (action == .open || ContinuousClock.now - start > .milliseconds(650)) {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                if isolated {
                    config.createsNewApplicationInstance = true
                    config.addsToRecentItems = false
                    config.arguments = ["-ApplePersistenceIgnoreState", "YES"]
                }
                requested = true
                Task { @MainActor [self] in
                    do { opened = try await workspace.openApplication(at: url, configuration: config) }
                    catch { self.error = error.localizedDescription }
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try check()
        let detail = error.map { " (\($0))" } ?? ""
        throw InputFailure.unavailable("\(name) launch timeout: \(last.description)\(detail)")
    }
}
