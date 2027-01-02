#if DEBUG
import AppKit
import EvalKit
import TandemCapture
import TandemCore
import TandemInput
import TandemLive
import TandemSession

/// The app under test owns the input tap, capture stream and model connection.
/// LaunchServices supplies the key for this run. Never consult the user's vault.
@MainActor struct AppTest {
    let mode: String, id: String
    let key: String
    // Relative file URLs cause getcwd to walk the parent folders of
    // mounted test volumes. The launcher already supplied the full path.
    let root: URL
    var file: URL { root.appendingPathComponent("logs/m3/" + id) }
    init?(arguments: [String]) {
        guard arguments.count == 4, arguments[1] == "--m3", UUID(uuidString:arguments[3]) != nil else { return nil }
        guard let root = ProcessInfo.processInfo.environment["TANDEM_TEST_ROOT"],
              root.hasPrefix("/"), FileManager.default.changeCurrentDirectoryPath(root) else { return nil }
        self.root = URL(fileURLWithPath:root,isDirectory:true)
        mode = arguments[2]
        id = arguments[3]
        key = ProcessInfo.processInfo.environment["OPENAI_API_KEY"] ?? ""
        unsetenv("OPENAI_API_KEY")
    }
    func write(_ data: Object) throws {
        var row = data
        row["log"] = id
        row["mode"] = mode
        try JSONSerialization.data(withJSONObject:row,options:.sortedKeys).write(to:file.appendingPathExtension("row"),options:.atomic)
    }
    func preflight() throws {
        try write(["mic":Permission.mic.allowed,"screen":Permission.screen.allowed,"access":AXIsProcessTrusted(),
                   "post":CGPreflightPostEventAccess(),"listen":CGPreflightListenEventAccess()])
    }
    // Numbers, waits and moving the insertion point. Scrolling is refused: it
    // acts on whatever is under the pointer, which may not be TextEdit.
    private static let reviewChords: Set<[String]> = [
        ["pageup"], ["pagedown"], ["home"], ["end"], ["up"], ["down"], ["left"], ["right"],
        ["cmd","up"], ["cmd","down"], ["cmd","left"], ["cmd","right"]
    ]
    static func reviewAllows(_ command: Command?) -> Bool {
        switch command {
        case .type(let text): text.allSatisfy { $0.isNumber || $0.isWhitespace }
        case .key(let chord): reviewChords.contains(chord)
        case .wait: true
        default: false
        }
    }
    // Leave startup and all controls to the operator. Recorded stop trials
    // permit only those commands in the foreground disposable TextEdit file.
    static func prepareReview(_ c: Controller, key: String, recording: ([Int16],[Int16])?) throws {
        guard !key.isEmpty else { throw Failure("Missing debug credential") }
        c.credentials.useUntilQuit(key)
        guard let (request, stop) = recording else { return }
        c.hasMicrophone = { true }  // The recording stands in for one.
        c.reviewRequest = { loop in
            loop.recordedStop = stop
            loop.beforeAct = { act in
                guard act.commands.allSatisfy(reviewAllows) else { throw Failure("Number typing only") }
            }
            loop.beforeEvent = { _ in
                guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.TextEdit"
                else { throw Failure("TextEdit lost focus") }
            }
            return .wav(request)
        }
    }
    // A network-disabled receiver does not confine the agent controlling it.
    // Pin a local delivery test to the same foreground process on every event.
    static func localCommand(_ command: Command?) -> Bool {
        switch command {
        // The bridge pastes interior paragraph breaks as verified literal
        // text. Never allow a trailing Return or a model-issued paste.
        case .type(let value):
            value.last?.isNewline != true && !value.contains { $0.isNewline && $0 != "\n" }
        case .key(["cmd","a"]), .key(["return"]), .click(_,_,.left,1), .wait: true
        default: false
        }
    }
    static func localReceiver(_ app: NSRunningApplication, root: URL) throws {
        let expected = root.appendingPathComponent("temp/Local Test.app/Contents/MacOS/LocalTest")
        guard app.bundleIdentifier == "dev.tandem.localreceiver",
              app.executableURL?.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path,
              !app.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        else { throw InputFailure.stale }
    }
    static func constrain(_ controller: Controller, root: URL) throws {
        guard let app = NSWorkspace.shared.frontmostApplication else { throw Failure("Missing local receiver") }
        try localReceiver(app,root:root)
        controller.constrainReview = { loop in
            loop.restrictCaptureToReceiver(app.processIdentifier)
            loop.beforeAct = { act in
                try localReceiver(app,root:root)
                guard act.commands.allSatisfy(localCommand) else { throw Failure("Outside local delivery test") }
            }
            loop.beforeEvent = { event in
                try localReceiver(app,root:root)
                if event.kind == .keyDown, event.key == "a", !DesktopSafety.isComposer(at:nil) {
                    throw Failure("Select All requires the local message field")
                }
                if let x = event.x, let y = event.y {
                    var element: AXUIElement?
                    var pid: pid_t = 0
                    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(x),Float(y),&element) == .success,
                          let element, AXUIElementGetPid(element,&pid) == .success, pid == app.processIdentifier
                    else { throw Failure("Pointer left the local receiver") }
                }
            }
        }
    }
    func perform(_ app: App) async {
        let c = app.controller
        do {
            if mode == "review-local" { try Self.constrain(c,root:root) }
            if mode == "review" || mode == "review-stop" || mode == "review-local" {
                let recording = mode == "review-stop" ? try (
                    WaveDevice.load(file.appendingPathExtension("wav")),
                    WaveDevice.load(file.appendingPathExtension("stop.wav"))) : nil
                try Self.prepareReview(c,key:key,recording:recording)
                return
            }
            if mode == "setup" {
                app.welcome.show()
                while app.welcome.window.isVisible {
                    try preflight()
                    try await Task.sleep(for:.seconds(1))
                }
            } else if mode == "preflight" { try preflight() }
            else if mode == "vault" {
                let vault = Vault(service:"dev.tandem.tests." + id)
                let sample = UUID().uuidString
                try vault.save(sample)
                defer { try? vault.remove() }
                guard try vault.read() == sample else { throw Failure("Readback failed") }
                try vault.remove()
                try write(["pass":try vault.read() == nil])
            }
            else if mode == "states" { try await states(app) }
            else {
                try Loop.preflight(mic:false)
                if mode == "capture" { try await capture(c) }
                else if mode.hasPrefix("click-") || mode.hasPrefix("return-") { try await confirm(c) }
                else {
                    guard !key.isEmpty else { throw Failure("Missing debug credential") }
                    if mode == "voice" { try await voice(c) }
                    else {
                        try await Eval.inApp(id:Int(mode) ?? -1,uuid:id,key:key,logs:Controller.logs) { loop,executor,request,seconds in
                            guard case .text(let text) = request else { throw Failure("Expected text") }
                            c.attach(loop,executor:executor,voice:false)
                            defer { c.detach() }
                            c.denyForMeasurement = true
                            let ready = loop.onReady, complete = loop.onAnswer
                            var result = ""
                            loop.onReady = { ready?(); c.bubble.enter(text) }
                            loop.onAnswer = { answer in
                                complete?(answer)
                                result = answer
                                loop.stop("Measurement complete")
                            }
                            _ = try await c.run(.text(""),key:key,seconds:seconds)
                            return result
                        }
                    }
                }
            }
        } catch {
            let reason = key.isEmpty ? String(describing:error) : "Measurement incomplete. Inspect the redacted session log."
            try? write(["pass":false,"reason":reason,"cleanup":false])
        }
        NSApp.terminate(nil)
    }
    func voice(_ c: Controller) async throws {
        let log = try AppMeter(Controller.logs.appendingPathComponent(id+".jsonl"),key:key)
        let executor = try TandemInput.Executor()
        let loop = Loop(executor:executor,log:log)
        c.attach(loop,executor:executor,voice:true)
        defer { c.detach() }
        c.denyForMeasurement = true
        let display = loop.onVoiceReply
        var reply = "", drain: Task<Void,Never>?
        defer { drain?.cancel() }
        loop.onVoiceReply = { [weak loop] partial in
            display?(partial)
            reply = partial
            drain?.cancel()
            drain = Task { [weak loop] in
                do { try await Task.sleep(for:.seconds(3)) } catch { return }
                loop?.stop("Audio measurement complete")
            }
        }
        loop.onAnswer = nil
        loop.beforeAct = { _ in throw Failure("Read-only voice check") }
        let result = try await c.run(.wav(WaveDevice.load(file.appendingPathExtension("wav"))),key:key,seconds:60)
        let answer = reply.isEmpty ? result : reply
        try write(["answer":answer,"buffers":loop.renderedBuffers,"seconds":log.seconds,"usd":log.usd,
                   "pass":loop.renderedBuffers > 0 && Self.voiceAnswerMatches(answer)])
    }
    // Debug arithmetic smoke test. A digit inside a different number or word
    // cannot demonstrate a correct response.
    static func voiceAnswerMatches(_ answer: String) -> Bool {
        let punctuation = CharacterSet(charactersIn: ".,!?…:;。！？“”‘’()")
        let words = answer.split(whereSeparator: { $0.isWhitespace }).map {
            String($0).trimmingCharacters(in: punctuation).lowercased()
        }.filter { !$0.isEmpty }
        // The smoke input asks for the sum of two and two. Permit the
        // repeated operands but never a competing numerical answer.
        guard let last = words.last, last == "4" || last == "four" else { return false }
        let numbers = NumberFormatter()
        numbers.locale = Locale(identifier:"en_US")
        numbers.numberStyle = .spellOut
        guard !words.dropLast().contains(where:{ $0.contains(where: \.isNumber) && Double($0) == nil }) else { return false }
        let prior = words.dropLast().compactMap { Double($0) ?? numbers.number(from:$0)?.doubleValue }
        return prior.isEmpty || prior == [2, 2]
    }
    private func fixture() throws -> (pid_t, CGRect) {
        let data = try Data(contentsOf:file.appendingPathExtension("fixture"))
        guard let line = data.split(separator:10).first,
              let row = try JSONSerialization.jsonObject(with:line) as? Object,
              let pid = row["pid"] as? pid_t, let number = row["window"] as? CGWindowID,
              let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == pid,
              app.executableURL?.lastPathComponent == "tandem-fixture",
              let win = (CGWindowListCopyWindowInfo(.optionIncludingWindow,number) as? [Object])?.first,
              win[kCGWindowOwnerPID as String] as? pid_t == pid,
              let dimensions = win[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation:dimensions),
              bounds.size == CGSize(width:512,height:320)
        else { throw Failure("No owned foreground fixture") }
        return (pid,bounds)
    }
    func confirm(_ c: Controller) async throws {
        let (pid,bounds) = try fixture()
        let log = try EventLog(url:Controller.logs.appendingPathComponent(id+".jsonl"),secret:"unused")
        let executor = try TandemInput.Executor()
        let loop = Loop(executor:executor,log:log)
        c.attach(loop,executor:executor,voice:false)
        defer { c.detach() }
        let click = mode.hasPrefix("click-"), approve = mode.hasSuffix("-yes")
        let x = Int(bounds.minX)+424, y = Int(bounds.minY)+157
        var authorized = false
        let bridge = ToolBridge(executor:executor,validate:{ event in
            guard authorized, try fixture().0 == pid else { throw Failure("Unapproved event") }
            if click {
                guard let a = event.x, let b = event.y, abs(a-Double(x)) < 2, abs(b-Double(y)) < 2,
                      DesktopSafety.sendLike(.init(x:a,y:b)) else { throw Failure("Outside Send") }
            } else if event.key != "return" { throw Failure("Unexpected key") }
        })
        let capture = Capture()
        try await capture.start()
        let record = try capture.shot(bridge:bridge).0
        try await capture.stop()
        let command: Object = click ? ["do":"click","x":x,"y":y] : ["do":"key","chord":"return"]
        let call: Object = ["frame_id":record.id,"effect":"external","commands":[command]]
        let act = try JSONDecoder().decode(Act.self,from:JSONSerialization.data(withJSONObject:call))
        let ticket = executor.generation
        let first = await bridge.run(act,ticket:ticket)
        guard first.results == [.confirm], executor.postedCount == 0 else {
            throw Failure("Missing gate (\(first.results.map(\.status)), \(executor.postedCount) posted events)")
        }
        let label = bridge.approvalTarget(act).label
        log.write("local",["type":"needs_confirmation","label":label,"posts":executor.postedCount])
        let start = ProcessInfo.processInfo.systemUptime
        if !mode.hasSuffix("-timeout") {
            Task {
                try await Task.sleep(for:.milliseconds(800))
                if c.decision.pending { c.bubble.choose(approve) }
            }
        }
        authorized = await bridge.approve(act,ask:c.confirm)
        let elapsed = ProcessInfo.processInfo.systemUptime-start
        let before = executor.postedCount
        if authorized { _ = await bridge.run(act,ticket:ticket,confirmed:true) }
        try await Task.sleep(for:.milliseconds(500))
        let receipts = try Data(contentsOf:file.appendingPathExtension("fixture")).split(separator:10).compactMap {
            try? JSONSerialization.jsonObject(with:$0) as? Object
        }.filter { $0["type"] as? String == "fixture.post" }
        let passed = before == 0 && authorized == approve && receipts.count == (approve ? 1 : 0)
            && (approve ? receipts.first?["method"] as? String == (click ? "click":"return") : executor.postedCount == 0)
            && (!mode.hasSuffix("-timeout") || elapsed >= Double(Decision.explicitSeconds))
        let row: Object = ["type":"decision","pass":passed,"label":label,"allowed":authorized,"seconds":elapsed,
                           "before":before,"events":executor.postedCount,"receipts":receipts.count]
        log.write("local",row)
        try write(row)
    }
    private func save(_ bitmap: NSBitmapImageRep, _ name: String) throws {
        let url = URL(fileURLWithPath:"docs/research/evidence/m3-"+name+".png")
        guard let data = bitmap.representation(using:.png,properties:[:]) else { throw Failure("No PNG") }
        try data.write(to:url)
    }
    func capture(_ c: Controller) async throws {
        let (_,bounds) = try fixture()
        let point = CGPoint(x:bounds.maxX-77,y:bounds.minY+50)
        c.bubble.placeOrb(at:Displays.toAppKit(.init(x:point.x,y:point.y+44)))
        c.bubble.show(expanded:false)
        try await Task.sleep(for:.milliseconds(400))
        let top = NSWindow.windowNumber(at:Displays.toAppKit(CGPoint(x:point.x+22,y:point.y+22)),belowWindowWithWindowNumber:0)
        guard c.bubble.views[0].window?.windowNumber == top else { throw Failure("Bubble not visible") }
        let capture = Capture()
        try await capture.start()
        let image = CIImage(cvPixelBuffer:try capture.buffer())
        try await capture.stop()
        guard try fixture().1 == bounds, let cg = CIContext().createCGImage(image,from:CGRect(
            x:bounds.minX,y:image.extent.height-bounds.maxY,width:bounds.width,height:bounds.height))
        else { throw Failure("No crop") }
        let bitmap = NSBitmapImageRep(cgImage:cg)
        try save(bitmap,"capture")
        let color = bitmap.colorAt(x:413+44,y:72)?.usingColorSpace(.sRGB)
        try write(["pass":(color?.redComponent ?? 0)>0.95,"window":top,"x":457,"y":72])
    }
    func states(_ app: App) async throws {
        func screenshot(_ views: [NSView], name: String) throws {
            let rect = views.map { $0.window!.convertToScreen($0.convert($0.bounds,to:nil)) }.reduce(CGRect.null) { $0.union($1) }
            let image = NSImage(size:rect.size)
            image.lockFocus()
            for v in views {
                let frame = v.window!.convertToScreen(v.convert(v.bounds,to:nil))
                let bitmap = v.bitmapImageRepForCachingDisplay(in:v.bounds)!
                v.cacheDisplay(in:v.bounds,to:bitmap)
                bitmap.draw(in:frame.offsetBy(dx:-rect.minX,dy:-rect.minY))
            }
            image.unlockFocus()
            try save(NSBitmapImageRep(data:image.tiffRepresentation!)!,name)
        }
        app.welcome.show()
        try await Task.sleep(for:.milliseconds(350))
        guard app.welcome.key.stringValue.isEmpty else { throw Failure("Expected empty field") }
        try screenshot([app.welcome.window.contentView!],name:"welcome")
        app.welcome.window.orderOut(nil)
        let bubble = app.controller.bubble
        for (phase,message) in zip(Phase.allCases,["Ready when you are.","Speak or type a request.",
                "Working on your request…","Working on your Mac…","Press return (may send) in the active window?\n\(Decision.explicitHint)","Missing Screen Recording permission"]) {
            bubble.render(phase,message,confirming:phase == .waiting,active:phase != .idle && phase != .error,
                          microphoneMuted:phase == .idle || phase == .error ? nil : false)
            bubble.show()
            try await Task.sleep(for:.milliseconds(180))
            try screenshot(bubble.views,name:String(describing:phase))
        }
        try write(["pass":true])
    }
}
#endif
