import AppKit
import TandemSession
import TandemInput
import TandemLive
import TandemCore

public enum Eval {
    @MainActor public static func main() {
        _ = NSApplication.shared
        Task { @MainActor in
            do {
                try Loop.preflight(mic: false)
                let args = CommandLine.arguments
                if args.count == 2 && args[1] == "--launch-check" { try await launchCheck(); exit(0) }
                if args.count == 2 && args[1] == "--cold-launches" { try await coldLaunches(); exit(0) }
                guard args.count >= 4, let id = Int(args[1]), let spec = try Spec.load().first(where: { $0.id == id }),
                      let key = ProcessInfo.processInfo.environment["OPENAI_API_KEY"], !key.isEmpty else {
                    throw Failure("Use scripts/eval.zsh ID COUNT")
                }
                let wav = args.count == 6 && args[4] == "--wav" ? URL(fileURLWithPath: args[5]) : nil
                guard spec.wav == true ? wav != nil : args.count == 4 else { throw Failure("Unexpected audio arguments") }
                try await run(spec, key: key, folder: URL(fileURLWithPath: args[2]), uuid: args[3], wav: wav)
            } catch {
                print(error)
                exit(1)
            }
        }
        NSApplication.shared.run()
    }

    public typealias Driver = @MainActor (Loop, TandemInput.Executor, Request, Int) async throws -> String

    #if DEBUG
    @MainActor public static func inApp(id: Int, uuid: String, key: String, logs: URL,
                                        drive: @escaping Driver) async throws {
        guard [1,2,3,5,9,11,19,22].contains(id), let spec = try Spec.load().first(where: { $0.id == id }) else {
            throw Failure("Unknown app test")
        }
        try await run(spec, key:key, folder:URL(fileURLWithPath:"logs/m3"), uuid:uuid, wav:nil,
                      logs:logs, drive:drive)
    }
    #endif

    @MainActor static func run(_ spec: Spec, key: String, folder: URL, uuid: String, wav: URL?,
                               logs: URL? = nil, drive: Driver? = nil) async throws {
        try await waitForQuietInput()
        let log = try Receipt((logs ?? folder).appendingPathComponent(uuid + ".jsonl"), key: key)
        let check = Check(spec)
        let executor = try TandemInput.Executor()
        let loop = Loop(executor: executor, log: log)
        if drive == nil {
            let frames = folder.appendingPathComponent(uuid + ".frames")
            try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions:0o700])
            loop.onScreenshot = { id, data in
                try data.write(to: frames.appendingPathComponent(id + ".jpg"), options: .atomic)
            }
        } else if check.privateWeb {
            executor.pinnedLaunch = check.browser.pin
        }
        loop.beforeAct = { act in
            if check.privateWeb {
                if drive != nil {
                    for case .openApp(let name) in act.commands {
                        guard spec.id != 3 || ["chrome","google chrome","com.google.chrome"].contains(name.lowercased()) else {
                            throw Failure("Isolated browser only")
                        }
                    }
                }
                try check.browser.check(act, spec: spec)
            }
            else {
                for command in act.commands {
                    if case .openApp(let name) = command, !spec.apps.contains(name), name != spec.bundle {
                        throw Failure("Outside task apps")
                    }
                }
            }
        }
        loop.beforeEvent = { event in
            if check.privateWeb { try check.browser.validate(event); return }
            guard let front = NSWorkspace.shared.frontmostApplication,
                  spec.apps.contains(front.localizedName ?? "") || front.bundleIdentifier == spec.bundle
            else { throw Failure("Outside task window") }
            if let x = event.x, let y = event.y {
                let id = NSWindow.windowNumber(at: Displays.toAppKit(CGPoint(x:x,y:y)), belowWindowWithWindowNumber:0)
                let row = (CGWindowListCopyWindowInfo(.optionIncludingWindow,CGWindowID(id)) as? [Object])?.first
                let pid = row?[kCGWindowOwnerPID as String] as? pid_t
                let owner = row?[kCGWindowOwnerName as String] as? String ?? ""
                if !insideTaskWindow(front: front.processIdentifier, hit: pid, owner: owner,
                                     accessibilityOwner: ownerAt(x: x, y: y)) {
                    throw Failure("Outside target app")
                }
            }
            if event.kind == .keyDown && event.text != nil && spec.cleanup == "discardOwnDocument" {
                try check.checkEditor()
            }
            if event.kind == .keyDown && event.text != nil && spec.cleanup == "removeOwnNote" {
                if check.createdRow == nil { check.observe() }
                guard let row = check.createdRow, row == check.table?.selected, check.ax?.focus == check.editor
                else { throw Failure("No new note selected") }
            }
        }
        log.observeResult = { check.observe() }
        let start = ProcessInfo.processInfo.systemUptime
        var passed = false, permission = false, cleanupOK = true
        var answer = "", reason = ""
        let monitor = Task { @MainActor in
            while !Task.isCancelled {
                if !CGPreflightScreenCaptureAccess() || !CGPreflightListenEventAccess() || !AXIsProcessTrusted() ||
                    permissionPrompt() {
                    permission = true
                    loop.stop("Permission required")
                    return
                }
                try? await pause(150)
            }
        }
        var findState: FindState?
        defer { monitor.cancel() }
        do {
            if drive != nil && spec.id == 3 { try check.browser.prepareChrome() }
            else { try await check.prepare() }
            if spec.verifier == "replaceDocument" { findState = FindState() }
            if let id = check.browser.preparedID {
                log.write("local",["type":"private_start","windowID":id])
            }
            if permission { throw Failure("Permission required") }
            let request: Request = try wav.map { .wav(try WaveDevice.load($0)) } ?? .text(drive != nil && spec.id == 3 ? spec.text.replacingOccurrences(of:"Safari",with:"Google Chrome") : spec.text)
            let limit = spec.seconds
            let watchdog = DispatchWorkItem { _exit(124) }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(limit + 6), execute: watchdog)
            defer { watchdog.cancel() }
            if let drive { answer = try await drive(loop,executor,request,limit) }
            else { answer = try await loop.start(request, key: key, seconds: limit, denyRisky: false) { _ in false } }
            watchdog.cancel()
            if !permission {
                passed = try check.verify(answer, meter: log.meter)
                reason = check.evidence
            }
        } catch {
            reason = log.safe(String(describing: error))
            if reason == "Permission required" || permissionPrompt() { permission = true }
        }
        if let violation = check.browser.violation { passed = false; reason = violation }
        // Grade at stop. Cleanup is reported and may halt subsequent runs.
        if !permission {
            do { try await check.cleanup() }
            catch { reason += " | " + log.safe(String(describing: error)); cleanupOK = false }
        }
        findState?.restore()
        let m = log.meter
        if permission { reason = "Permission required" }
        let row: Object = ["task": spec.id, "log": uuid, "pass": passed && !permission,
            "seconds": m.request == nil ? ProcessInfo.processInfo.systemUptime - start : m.seconds,
            "acts": m.calls, "wrong": check.wrong(m), "clicks": m.clicks.count, "usd": m.usd,
            "duration": m.duration, "missing": m.missing, "reason": reason, "answer": log.safe(answer),
            "page": check.pageEvidence?.page as Any? ?? NSNull(),
            "answerEvidence": check.pageEvidence?.answer as Any? ?? NSNull(),
            "match": check.pageEvidence?.matches as Any? ?? NSNull(),
            "startWindow": check.browser.preparedID as Any? ?? NSNull(),
            "choices": check.browser.choices, "fares": check.flightRows.map(\.summary),
            "browser": check.browser.selected?.localizedName ?? "",
            "cleanup": cleanupOK && !permission]
        log.write("local", ["type": "evaluation","row":row])
        let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
        try data.write(to: folder.appendingPathComponent(uuid + ".row"))
        if permission { exit(77) }
        if !cleanupOK { exit(78) }
        exit(0)
    }

    @MainActor static func permissionPrompt() -> Bool {
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [Object] ?? []
        for window in windows {
            guard let owner = window[kCGWindowOwnerName as String] as? String else { continue }
            if ["UserNotificationCenter", "SecurityAgent", "CoreServicesUIAgent", "TCCAccessRequest"].contains(owner) { return true }
            if let title = window[kCGWindowName as String] as? String,
               contains(title, #"would like (to access|permission)|wants access to|allow .* to access"#) { return true }
        }
        return false
    }
}
