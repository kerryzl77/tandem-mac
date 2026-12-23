import AppKit
import TandemInput
import TandemCore
import TandemLive

@MainActor func launchCheck() async throws {
    let input = try TandemInput.Executor()
    let bridge = ToolBridge(executor: input)
    let bundle = "com.apple.TextEdit"
    guard NSRunningApplication.runningApplications(withBundleIdentifier: bundle).allSatisfy({ $0.activationPolicy != .regular })
    else { throw Failure("Launch check requires a closed editor") }
    var own: NSRunningApplication?
    defer { if let own, application(own.processIdentifier).windows.allSatisfy({ $0.first("AXTextArea")?.content.isEmpty != false }) { own.terminate() } }
    func open(_ stage: String) async throws -> AXUIElement {
        bridge.record(id: stage, mapping: Displays.mapping(for: Displays.main))
        let result = await bridge.run(Act(frameID: stage, commands: [.openApp("TextEdit")]), ticket: 0)
        guard result.results == [.ok], let app = input.openedApplication, own == nil || own == app,
              app.bundleIdentifier == bundle, app.isActive else { throw Failure(result.note ?? "Unexpected process") }
        own = app
        let ax = application(app.processIdentifier)
        guard let win = ax.window, win.value("AXMinimized") as? Bool != true else { throw Failure("No visible editor") }
        print("\(stage) succeeded, PID \(app.processIdentifier)")
        return ax
    }
    let ax = try await open("cold")
    if ax.focus?.role != "AXTextArea" {
        guard ax.window?.first("AXButton", title: "New Document")?.press() == true else { throw Failure("No new document button") }
        try await pause(700)
    }
    guard ax.focus?.role == "AXTextArea", ax.focus?.content == "", let window = ax.window else { throw Failure("No empty editor") }
    AXUIElementSetAttributeValue(ax, kAXHiddenAttribute as CFString, kCFBooleanTrue)
    try await pause()
    guard own?.isHidden == true else { throw Failure("Did not hide") }
    _ = try await open("hidden")
    AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
    try await pause(600)
    guard window.value("AXMinimized") as? Bool == true else { throw Failure("Did not minimize") }
    _ = try await open("minimized")
    try await pause()
    guard window.element("AXCloseButton")?.press() == true else { throw Failure("Cannot close empty editor") }
    try await pause(500)
    guard ax.windows.isEmpty, own?.isTerminated == false else { throw Failure("Expected running without windows") }
    _ = try await open("no windows")
}

@MainActor func coldLaunches() async throws {
    let executor = try TandemInput.Executor()
    let ticket = executor.generation
    for round in 1...10 {
        for (name, bundle) in [("TextEdit","com.apple.TextEdit"), ("Calculator","com.apple.calculator")] {
            guard NSRunningApplication.runningApplications(withBundleIdentifier: bundle).allSatisfy({ $0.activationPolicy != .regular })
            else { throw Failure("Requires a cold launch of \(name)") }
            guard !Eval.permissionPrompt() else { throw Failure("Permission required") }
            let start = ProcessInfo.processInfo.systemUptime
            let watcher = Task { @MainActor in
                while !Task.isCancelled {
                    if Eval.permissionPrompt() { executor.stop("Permission required"); return }
                    try? await pause(125)
                }
            }
            defer { watcher.cancel() }
            try await executor.execute(.openApp(name), mapping: Displays.mapping(for: Displays.main), ticket: ticket)
            let seconds = ProcessInfo.processInfo.systemUptime - start
            guard let own = executor.openedApplication, own.bundleIdentifier == bundle, own.isActive,
                  let window = application(own.processIdentifier).window,
                  window.value("AXMinimized") as? Bool != true,
                  window.first("AXTextArea")?.content.isEmpty != false,
                  !Eval.permissionPrompt() else { throw Failure("Cannot establish clean test window") }
            print(round, name, own.processIdentifier, String(format:"%.3f",seconds))
            try executor.check(ticket)
            own.terminate()
            for _ in 0..<80 where !own.isTerminated { try await pause(100) }
            guard own.isTerminated else { throw Failure("Normal termination did not complete") }
            try await pause(350)
        }
    }
}
