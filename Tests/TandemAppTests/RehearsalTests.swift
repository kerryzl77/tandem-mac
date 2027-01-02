#if DEBUG
import AppKit
import ClockSupport
import Testing
@testable import TandemInput
@testable import TandemCapture
import TandemCore
@testable import TandemLive
import TandemMemory
@testable import TandemSession
@testable import TandemApp

// Offline: an invented service, a manual clock, and result files in a temporary folder.

@MainActor private final class Service: Brain {
    var legacyActions = false
    let (events, out) = AsyncStream<Data>.makeStream()
    var posts = 0, sent = [String](), closed = false
    var fails = false
    func connect(key: String) async throws { posts += 1; if fails { throw Failure("dropped") } }
    func send(_ event: Object) throws { sent.append(event["type"] as? String ?? "") }
    func close() { closed = true; out.finish() }
    func say(_ event: Object) throws { out.yield(try JSONSerialization.data(withJSONObject:event)) }
}

@MainActor private final class Bill {
    let clock = ManualClock()
    var saved = [RehearsalMeter.Totals](), stops = [RehearsalMeter.Stop](), broken = false
    let meter: RehearsalMeter
    init(_ prior: Double = 0, limit: Double = RehearsalMeter.usual, voice: Bool = false) throws {
        final class Box { weak var bill: Bill? }
        let box = Box()
        meter = try #require(RehearsalMeter(prior:prior,limit:limit,voice:voice,clock:clock) { totals in
            if box.bill?.broken == true { throw Failure("disk") }
            box.bill?.saved.append(totals)
        })
        box.bill = self
        meter.onStop = { [unowned self] in stops.append($0) }
    }
    func see(_ event: Object) { meter.observe(try! JSONSerialization.data(withJSONObject:event)) }
    func done(_ id: String, _ input: Int, _ output: Int, type: String = "response.completed") {
        see(["type":type,"response":["id":id,"usage":["input_tokens":input,"output_tokens":output]]])
    }
    var last: RehearsalMeter.Totals { saved.last! }
}
private let one = 0.36048            // 272,000 input at $1.25 and 4,096 output at $5 per million.
private let close30 = 0.035          // 30 seconds of connection time.
private func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-6 }

@MainActor @Test func rehearsalMeterAcceptsOnlyAUsableEarlierTotal() {
    for bad in [-0.01,3.500001,.nan,.infinity,-.infinity,100] { #expect(RehearsalMeter(prior:bad) { _ in } == nil) }
    for good in [0,0.42,3.5] { #expect(RehearsalMeter(prior:good) { _ in } != nil) }
}

@MainActor @Test func rehearsalChargesTimeFromTheConnectionAttempt() throws {
    let bill = try Bill(0.42)
    bill.clock.advance(.seconds(120))                     // The key is being typed. Nothing is billed.
    #expect(near(bill.meter.current(closed:true).total,0.42))
    try bill.meter.connect()
    #expect(near(bill.last.total,0.42 + close30) && bill.last.connections == 1)
    bill.clock.advance(.seconds(60))
    try bill.meter.tick()
    #expect(near(bill.last.spent,0.07 + close30) && near(bill.meter.current(closed:true).spent,0.07))
    try bill.meter.request()
    #expect(near(bill.last.reserved,one) && bill.last.requests == 1)     // On disk before the request goes out.
    bill.see(["type":"response.created","response":["id":"a"]])
    bill.done("a",100_000,1_000)
    bill.done("a",100_000,1_000)                          // Repeated reports count once.
    #expect(near(bill.last.spent,0.07 + close30 + 0.125 + 0.005) && bill.last.reserved == 0)
    #expect(bill.last.input == 100_000 && bill.last.output == 1_000 && bill.stops.isEmpty)
}

// Room for exactly one response, then one ten-thousandth of a dollar less.
@MainActor @Test(arguments:[0,0.0001]) func rehearsalRequestThatCouldPassTheLimitIsNeverSent(_ over: Double) async throws {
    let bill = try Bill(3.5 - 2 * close30 - one - 1e-6), service = Service()
    let paid = MeteredTransport(service,meter:bill.meter)
    try await paid.connect(key:"x")
    bill.clock.advance(.seconds(30 + over / 0.07 * 60))
    try paid.send(["type":"response.item.create","item":["output":"ok"]])
    if over == 0 {
        try paid.send(["type":"response.create"])
        #expect(service.sent == ["response.item.create","response.create"] && bill.stops.isEmpty)
    } else {
        #expect(throws:RehearsalMeter.Stop.cost) { try paid.send(["type":"response.create"]) }
        #expect(throws:RehearsalMeter.Stop.cost) { try paid.send(["type":"response.item.create"]) }
        #expect(service.sent == ["response.item.create"] && bill.stops == [.cost])
    }
}

// The next request may carry everything so far, the new text, and an allowance for images and speech.
@MainActor @Test(arguments:[0,1]) func rehearsalRequestThatCouldReachLongContextIsNeverSent(_ over: Int) async throws {
    let bill = try Bill(), service = Service()
    let paid = MeteredTransport(service,meter:bill.meter)
    try await paid.connect(key:"x")
    try paid.send(["type":"response.create"])
    bill.see(["type":"response.created","response":["id":"a"]])
    bill.done("a",170_000,1_000)
    try paid.send(["type":"response.item.create","item":["output":String(repeating:"a",count:1_000 + over)]])
    if over == 0 { try paid.send(["type":"response.create"]) }
    else { #expect(throws:RehearsalMeter.Stop.context) { try paid.send(["type":"response.create"]) } }
    #expect(service.sent.filter { $0 == "response.create" }.count == 2 - over)
    #expect(bill.stops == (over == 0 ? [] : [.context]))
}

// The service reported more than the allowance expected. The long rates are unknown, so no budget is left.
@MainActor @Test(arguments:[272_000,272_001]) func rehearsalLongContextReportLeavesNoBudget(_ input: Int) throws {
    let bill = try Bill()
    try bill.meter.connect()
    try bill.meter.request()
    bill.done("a",input,10)
    #expect(bill.stops == (input == 272_000 ? [] : [.context]))
    #expect((RehearsalMeter(prior:bill.last.total) { _ in } == nil) == (input > 272_000))
}

@MainActor @Test(arguments:["silent","cut","wrapped","late"]) func rehearsalResponseWithoutUsageKeepsItsReserveAndStops(_ route: String) throws {
    let bill = try Bill()
    try bill.meter.connect()
    try bill.meter.request()
    switch route {
    case "cut": bill.see(["type":"response.cancelled","response":["id":"a"]])
    case "wrapped": bill.see(["type":"response.event","event":["type":"response.failed","response":["id":"a","usage":NSNull()]]])
    case "late":
        bill.clock.advance(.seconds(59))
        bill.see(["type":"response.event","event":["type":"response.completed","response":["id":"a","usage":["input_tokens":8,"output_tokens":1]]]])
    default: break
    }
    bill.clock.advance(.seconds(route == "late" ? 1 : 59))
    try bill.meter.tick()
    bill.clock.advance(.seconds(1))
    if route == "late" { try bill.meter.tick(); #expect(bill.meter.current().reserved == 0); return }
    #expect(throws:RehearsalMeter.Stop.usage) { try bill.meter.tick() }
    #expect(bill.stops == [.usage] && near(bill.meter.current(closed:true).reserved,one))
}

@MainActor @Test func rehearsalCountsResponsesTheServiceStartsItself() throws {
    let bill = try Bill(3.5 - 2 * one - close30 - 0.0001)
    try bill.meter.connect()
    try bill.meter.request()
    bill.see(["type":"response.created","response":["id":"mine"]])
    bill.see(["type":"session.delegation.created","delegation":["response_id":"own"]])
    #expect(bill.meter.current().requests == 1 && near(bill.last.reserved,2 * one) && bill.stops.isEmpty)
    bill.see(["type":"session.delegation.created","delegation":["response_id":"third"]])
    #expect(bill.stops == [.cost] && near(bill.last.reserved,3 * one))
}

@MainActor @Test func rehearsalEndsAfterFifteenMinutesAndWhenItsFileFails() throws {
    let late = try Bill()
    late.clock.advance(.seconds(600))
    try late.meter.connect()
    late.clock.advance(.seconds(299))
    try late.meter.tick()
    late.clock.advance(.seconds(1))
    #expect(throws:RehearsalMeter.Stop.time) { try late.meter.tick() }
    let disk = try Bill()
    try disk.meter.connect()
    disk.broken = true
    #expect(throws:RehearsalMeter.Stop.file) { try disk.meter.request() }
    #expect(throws:RehearsalMeter.Stop.file) { try disk.meter.connect() }
    #expect(disk.stops == [.file])
}

// A second connection for any reason: refused before the request that opens it.
@MainActor @Test(arguments:["open","dropped"]) func rehearsalOpensOneConnection(_ first: String) async throws {
    let bill = try Bill(), one = Service(), two = Service()
    one.fails = first == "dropped"
    try? await MeteredTransport(one,meter:bill.meter).connect(key:"x")
    await #expect(throws:RehearsalMeter.Stop.connection) { try await MeteredTransport(two,meter:bill.meter).connect(key:"x") }
    #expect(one.posts == 1 && two.posts == 0 && bill.stops == [.connection] && bill.last.connections == 1)
}

// The product's own reconnect loop, with and without the meter. A dropped link and a planned renewal
// arrive there as a closed connection, a full history as its own error.
@MainActor @Test(arguments:["closed","history","remote"],[true,false])
func rehearsalSessionIsNeverRenewed(_ cause: String, _ metered: Bool) async throws {
    let bill = try Bill(), clock = ManualClock()
    let loop = Loop(executor:TandemInput.Executor(testSink:CGEventPoster(sink:{ _ in })),log:Quiet())
    loop.clock = clock
    loop.onAnswer = { _ in }
    if metered { loop.meter = bill.meter }
    #expect(loop.renews == !metered)
    var posts = 0
    let run = Task {
        try await loop.sustain(renew:loop.renews,deadline:nil) { _ in
            let service = Service()
            if metered { try await MeteredTransport(service,meter:bill.meter).connect(key:"x") } else { try await service.connect(key:"x") }
            posts += service.posts
            if posts == 2 { return "second" }
            switch cause {
            case "history": throw BackendHistory.Rollover()
            case "remote": throw Failure("Backend response input history is limited to 100")
            default: throw Failure(LiveBrain.closedMessage)
            }
        }
    }
    for _ in 0..<200 { clock.advance(.seconds(1)); await Task.yield() }
    let end = await run.result
    if metered { #expect(posts == 1); #expect(throws:(any Error).self) { try end.get() } }
    else { #expect(posts == 2); #expect(try end.get() == "second") }
}
private final class Quiet: SessionLog {
    func write(_ direction: String,_ event: Object) {}
    func safe(_ text: String) -> String { text }
}

@MainActor private final class Mock: Confinement.Machine {
    var there = true
    func running(_ pid: pid_t) -> Confinement.Running? {
        there ? .init(started:1_000_002,bundleID:"local.tandem.mock.mail",executable:"/tmp/FinchMail.app/Contents/MacOS/FinchMail",
                      stamp:.init(file:1,size:9,modified:500,changed:500)) : nil
    }
    func digest(_ path: String) -> String? { String(repeating:"a",count:64) }
    func name(_ pid: pid_t) -> String? { "Finch Mail" }
    func front() -> pid_t? { 502 }
    func keyboard() -> Confinement.Focus? { .init(pid:502,window:21) }
    func hit(_ point: CGPoint) -> Confinement.Hit? { nil }
    func pointer() -> CGPoint { .zero }
    func onScreen() -> [Confinement.Surface] { [.init(number:21,pid:502,layer:23)] }
    func isWebHelper(_ pid: pid_t, of owner: pid_t) -> Bool { false }
}

@MainActor private final class Launch {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var list: URL { folder.appendingPathComponent("launch.json") }
    let machine = Mock(), clock = ManualClock()
    var exits = [Int32](), checked = 0, lost: CaptureProbe.Code?
    init(_ prior: Any? = 0.42, cover: Int? = 22, app: Int = 23, voice: Any? = nil, limit: Any? = nil) throws {
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        var file: Object = ["contract":2,"screens":1,"processes":[["pid":502,"start_sec":1,"start_usec":2,"bundle_id":"local.tandem.mock.mail",
            "executable":"/tmp/FinchMail.app/Contents/MacOS/FinchMail","sha256":String(repeating:"a",count:64),
            "windows":[["number":21,"layer":app,"bounds":[0,0,9,9]]]] as Object]]
        file["prior_usd"] = prior
        file["voice"] = voice
        file["limit_usd"] = limit
        if let cover { file["covers"] = ["pid":500,"layer":cover] as Object }
        try JSONSerialization.data(withJSONObject:file).write(to:list)
    }
    func open(passed: Bool = true, permitted: Bool = true, microphone: Bool = false, memory: String? = nil) throws -> Rehearsal {
        let made = try Rehearsal(list:list,machine:machine,clock:clock,memory:memory,permitted:{ permitted },microphone:{ microphone }) { [self] _ in checked += 1; if !passed { throw Failure("no") }; return { self.lost.map { CaptureProbe.Loss($0) } } }
        made.leave = { [self] in exits.append($0) }
        made.leaveHung = { _ in }            // A slow test machine must not end the test process.
        return made
    }
    var row: Object? {
        (try? Data(contentsOf:Rehearsal.result(list))).flatMap { try? JSONSerialization.jsonObject(with:$0) as? Object }
    }
    func left() async throws { for _ in 0..<200 where exits.isEmpty { try await Task.sleep(for:.milliseconds(5)) } }
}

@MainActor @Test(arguments:["missing","text","bool","negative","over","noCover","highCover","highApp","memory","permission","preflight","list","used"])
func rehearsalRefusesToStart(_ fault: String) throws {
    let values: [String:Any] = ["text":"0.42","bool":true,"negative":-0.01,"over":3.51]
    let launch = try Launch(fault == "missing" ? nil : values[fault] ?? 0.42,
        cover:["noCover":nil,"highCover":24][fault] ?? 22,app:fault == "highApp" ? 24 : 23)
    if fault == "list" { launch.machine.there = false }
    if fault == "used" { try Data("earlier".utf8).write(to:Rehearsal.result(launch.list)) }
    let refused = #expect(throws:Rehearsal.Refused.self) { try launch.open(passed:fault != "preflight",permitted:fault != "permission",memory:fault == "memory" ? "/tmp" : nil) }
    let expected = ["memory":"memory","permission":"permission","preflight":"preflight","list":"list","used":"used","noCover":"layers","highCover":"layers","highApp":"layers"][fault] ?? "prior_usd"
    #expect(refused?.reason == expected)
    if fault == "used" { #expect(try Data(contentsOf:Rehearsal.result(launch.list)) == Data("earlier".utf8)); return }
    #expect(launch.row?["stage"] as? String == "refused" && launch.row?["reason"] as? String == expected)
}

@MainActor @Test func rehearsalCrashLeavesAUsableTotal() throws {
    let launch = try Launch(), run = try launch.open()
    #expect(launch.checked == 1 && launch.row?["stage"] as? String == "ready")
    try run.meter.connect()
    try run.meter.request()
    // The process dies here. The file is what the next prior_usd is read from.
    let row = try #require(launch.row), total = try #require(row["total_usd"] as? Double)
    #expect(row["stage"] as? String == "session" && near(total,0.42 + close30 + one))
    #expect(RehearsalMeter(prior:total) { _ in } != nil)
}

@MainActor @Test(arguments:["foreground-lost","guard-lost","displays-changed","window-changed","list","spending","over","quiet"]) func rehearsalEndsTheProcessWithItsLastTotal(_ cause: String) async throws {
    let launch = try Launch(), run = try launch.open()
    var stops = 0, open = true
    run.stopSession = { stops += 1; open = false }
    run.sessionOpen = { open }
    try run.meter.connect()
    run.start()
    #expect(!run.over)
    switch cause {
    case "list": launch.machine.there = false
    case "spending": launch.clock.advance(.seconds(900))
    case "over": run.end(.ended,"session-over")
    case "quiet":
        try await Task.sleep(for:.milliseconds(120))
        #expect(!run.over && launch.exits.isEmpty)
        run.end(.ended,"done")
        try await launch.left()
        return
    default: launch.lost = try #require(CaptureProbe.Code(rawValue:cause))
    }
    for _ in 0..<200 where !run.over { try await Task.sleep(for:.milliseconds(5)) }
    #expect(run.over && run.confinement.ended != nil && run.meter.stopped != nil)   // Refused before anything else runs.
    #expect(throws:(any Error).self) { try run.meter.request() }
    run.end(.ended,"again")
    try await launch.left()
    #expect(stops == 1 && launch.exits == [["spending":3,"over":0][cause] ?? 4])
    #expect(launch.row?["stage"] as? String == ["spending":"spending","over":"ended"][cause] ?? "aborted")
    #expect(launch.row?["reason"] as? String == ["list":"guard-lost","spending":"time-limit","over":"session-over"][cause] ?? cause)
}

// The main thread hangs: the other thread ends the process and keeps the last total.
@MainActor @Test(arguments:["session","spending"]) func rehearsalHungProcessKeepsItsTotal(_ stage: String) throws {
    let launch = try Launch(), run = try launch.open()
    try run.meter.connect()
    if stage == "spending" { launch.clock.advance(.seconds(900)); try? run.meter.tick() }
    let total = try #require(launch.row?["total_usd"] as? Double)
    let code = Rehearsal.stuck(Rehearsal.result(launch.list),CaptureProbe.Watch.line(.timeout))
    #expect(code == (stage == "session" ? 4 : 3) && launch.row?["total_usd"] as? Double == total)
    #expect(launch.row?["reason"] as? String == (stage == "session" ? "timeout" : "time-limit"))
}

private func real(_ url: URL) -> String { realpath(url.path,nil).map { found in defer { free(found) }; return String(cString:found) } ?? url.path }

// Whoever asks for memory in a rehearsal, with whatever folder, gets the one in its RUN folder.
@MainActor @Test func rehearsalNeverTouchesTheOwnersMemory() throws {
    let files = FileManager.default, owner = files.temporaryDirectory.appendingPathComponent("owner-" + UUID().uuidString)
    defer { try? files.removeItem(at:owner) }
    let mine = try MemoryStore(directory:owner,enabled:true)
    _ = try mine.remember("The sentinel printer is called Maple",origin:.user,session:"owner")
    _ = mine.begin("Sentinel task",session:"owner")       // Loading marks an open task as interrupted.
    func state() throws -> [String:Data] {
        Dictionary(uniqueKeysWithValues:try files.contentsOfDirectory(atPath:owner.path).map { ($0,try Data(contentsOf:owner.appendingPathComponent($0))) })
    }
    let before = try state(), launch = try Launch(), controller = Controller()
    controller.rehearsal = try launch.open()
    controller.loadMemory(folder:owner,enabled:true)
    let store = try #require(controller.memory)
    #expect(!controller.memorySummary().contains("Maple"))
    _ = try store.remember("Practice fact",origin:.user,session:"run")
    #expect(controller.setMemory(false) == nil && controller.setMemory(true) == nil)
    #expect(controller.memorySummary().contains("Practice fact"))
    #expect(controller.eraseMemory() == nil)
    #expect(try state() == before)
    #expect(store.file.path.hasPrefix(real(launch.folder) + "/"))
}

// TANDEM_MEMORY_DIR missing, inside the run folder, or pointing anywhere else.
@MainActor @Test(arguments:["missing","blank","new","empty","used","usedDefault","run","outside","outsideNew","dots","linkOut","defaultLinkOut","deadLink","relative","owner","ownerRun","ownerNewCase"])
func rehearsalMemoryFolderIsInsideTheRun(_ route: String) throws {
    let files = FileManager.default, base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    let run = base.appendingPathComponent("run"), other = base.appendingPathComponent("other"), owner = base.appendingPathComponent("run/kept/Memory")
    defer { try? files.removeItem(at:base) }
    for folder in [run,other] { try files.createDirectory(at:folder,withIntermediateDirectories:true) }
    let inside = run.appendingPathComponent("facts"), plain = run.appendingPathComponent("memory")
    var list = run.appendingPathComponent("launch.json"), asked: String? = inside.path
    switch route {
    case "missing": asked = nil
    case "blank": asked = ""
    case "empty": try files.createDirectory(at:inside,withIntermediateDirectories:false)
    case "used": try files.createDirectory(at:inside,withIntermediateDirectories:false); try Data("x".utf8).write(to:inside.appendingPathComponent(".old"))
    case "usedDefault": asked = nil; try files.createDirectory(at:plain,withIntermediateDirectories:false); try Data("x".utf8).write(to:plain.appendingPathComponent("memory.json"))
    case "run": asked = run.path
    case "outside": asked = other.path
    case "outsideNew": asked = other.appendingPathComponent("new").path
    case "dots": asked = run.path + "/../other"
    case "linkOut": try files.createSymbolicLink(at:inside,withDestinationURL:other)
    case "defaultLinkOut": asked = nil; try files.createSymbolicLink(at:plain,withDestinationURL:other)
    case "deadLink": try files.createSymbolicLink(at:inside,withDestinationURL:other.appendingPathComponent("gone"))
    case "relative": asked = "facts"
    case "owner": try files.createDirectory(at:owner,withIntermediateDirectories:true); asked = owner.path
    case "ownerRun", "ownerNewCase":      // The list itself sits beside the owner's folder.
        try files.createDirectory(at:owner.deletingLastPathComponent(),withIntermediateDirectories:true)
        if route == "ownerRun" { try files.createDirectory(at:owner,withIntermediateDirectories:false) }
        list = owner.deletingLastPathComponent().appendingPathComponent("launch.json"); asked = nil
    default: break
    }
    let found = try? Rehearsal.memoryFolder(list,asked:asked,owner:owner)
    let good = ["missing","blank","new","empty"].contains(route)
    #expect((found != nil) == good)
    if let found {
        #expect(found.path == real(["missing","blank"].contains(route) ? plain : inside))
        #expect(try files.contentsOfDirectory(atPath:found.path).isEmpty)
    }
    #expect(try files.contentsOfDirectory(atPath:other.path).isEmpty)
}

// The capture check returns before any controller exists, and nothing else opens a memory folder.
@Test func rehearsalMemoryHasOneDoor() throws {
    let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
    var makers = [String](), clipboard = [String]()
    for module in ["TandemApp","TandemInput","TandemCapture","TandemSession","TandemCore","TandemLive"] {
        for name in try FileManager.default.contentsOfDirectory(atPath:root.appendingPathComponent(module).path) where name.hasSuffix(".swift") {
            let text = try String(contentsOf:root.appendingPathComponent(module + "/" + name),encoding:.utf8)
            if text.contains("MemoryStore(directory") { makers.append(name) }
            if text.contains("board:.general") || text.contains("NSPasteboard.general") { clipboard.append(name) }
            if module == "TandemCapture" { #expect(!text.contains("TandemMemory") && !text.contains("NSPasteboard")) }
        }
    }
    #expect(makers == ["Controller.swift"] && clipboard == ["Executor.swift"])
    let main = try String(contentsOf:root.appendingPathComponent("TandemApp/main.swift"),encoding:.utf8)
    let order = try ["CaptureProbe.preflightAndExit","try Rehearsal(list:list","let delegate = App()","delegate.confine(rehearsal)","application.run()"]
        .map { try #require(main.range(of:$0)).lowerBound }
    #expect(order == order.sorted())
}

// Long text and paragraphs normally go through the clipboard. A rehearsal types the first and refuses the second.
@MainActor @Test func confinedPasteLeavesTheClipboardAlone() async throws {
    let launch = try Launch(), executor = TandemInput.Executor(testSink:CGEventPoster(sink:{ _ in }))
    executor.confine(try launch.open().confinement)
    let map = Mapping(shotW:9,shotH:9,display:.init(id:1,x:0,y:0,widthPt:9,heightPt:9,scale:1))
    func paste(_ text: String) async throws -> Bool {
        try await executor.paste(text,mapping:map,ticket:executor.generation,validate:{ _ in },matches:{ true })
    }
    #expect(try await !paste(String(repeating:"long ",count:40)))
    for text in ["one\ntwo","one\r\ntwo","one\u{2029}two"] { await #expect(throws:InputFailure.self) { try await paste(text) } }
}

// The owner's saved voice setting is on. The rehearsal stays typed and changes no saved setting.
@MainActor @Test func rehearsalIsTypedOnlyAndSavesNoSetting() throws {
    _ = NSApplication.shared
    let defaults = UserDefaults.standard, before = defaults.object(forKey:"voice")
    defaults.set(true,forKey:"voice")
    defer { defaults.set(before,forKey:"voice") }
    let app = App(), controller = app.controller
    controller.hasMicrophone = { true }
    controller.microphoneAllowed = { true }
    for control in [Loop.StartControl.bubble,.shortcut,.textField] { #expect(try controller.startsWithMicrophone(control)) }
    app.confine(try Launch().open())
    // The saved key is neither read nor replaced. A typed one works for this run.
    #expect(!controller.credentials.available)
    #expect(try controller.credentials.current() == nil)
    #expect(throws:(any Error).self) { try controller.credentials.persist("x") }
    #expect(app.welcome.saveButton.isHidden)
    controller.credentials.useUntilQuit("typed")
    #expect(try controller.credentials.current() == "typed")
    for control in [Loop.StartControl.bubble,.shortcut,.textField] { #expect(try !controller.startsWithMicrophone(control)) }
    // Visible above the covers at 22 and the practice apps at 23.
    #expect(app.welcome.window.level.rawValue == 24 && controller.bubble.home.level.rawValue == 25)
    #expect(App().welcome.window.level == .normal)
    var asked = 0
    app.welcome.requestMic { asked += 1 }                 // Answers itself. macOS is never asked.
    #expect(asked == 1 && app.welcome.micStatus() == .denied)
    #expect(!controller.bubble.savesPosition)
    let session = Loop(executor:TandemInput.Executor(testSink:CGEventPoster(sink:{ _ in })),log:Quiet())
    try controller.confineRehearsal(session)
    #expect(session.meter != nil && session.capture.confinement != nil && Request.text("").makeDevice() != nil)
    #expect(defaults.object(forKey:"voice") as? Bool == true)
}
#endif

#if DEBUG
// With voice, an interrupted answer that never reports its usage stays charged and the talk goes on.
// The dollar limit and the longer clock still end it.
@MainActor @Test func rehearsalVoiceSurvivesInterruptedAnswers() throws {
    let bill = try Bill(0.32,limit:3.5,voice:true)
    try bill.meter.connect()
    try bill.meter.request()
    bill.see(["type":"response.cancelled","response":["id":"a"]])
    bill.clock.advance(.seconds(600))
    try bill.meter.tick()
    try bill.meter.request()                                      // The next ordinary turn.
    bill.done("b",20_000,100)
    #expect(bill.stops.isEmpty && near(bill.meter.current().reserved,one))
    bill.clock.advance(.seconds(1199))
    try bill.meter.tick()
    bill.clock.advance(.seconds(1))
    #expect(throws:RehearsalMeter.Stop.time) { try bill.meter.tick() }
    let poor = try Bill(3.5 - 2 * one - close30 - 0.0001,voice:true)
    try poor.meter.connect()
    for _ in 0..<2 { try poor.meter.request(); poor.see(["type":"response.cancelled","response":["id":"x"]]) }
    #expect(throws:RehearsalMeter.Stop.cost) { try poor.meter.request() }
}

@MainActor @Test func rehearsalLimitComesFromItsList() throws {
    for bad in [0,-1,10.01,"5",true] as [Any] {
        let launch = try Launch(limit:bad)
        #expect(throws:Rehearsal.Refused.self) { try launch.open() }
        #expect(launch.row?["reason"] as? String == "limit_usd")
    }
    #expect(throws:Rehearsal.Refused.self) { try Launch(3.6).open() }
    _ = try Launch(3.6,limit:5).open()
    let bill = try Bill(3.6,limit:5)
    try bill.meter.connect()
    for _ in 0..<3 { try bill.meter.request() }
    #expect(throws:RehearsalMeter.Stop.cost) { try bill.meter.request() }
}

// Voice needs `"voice": true` in the list and a microphone this build may already use.
@MainActor @Test(arguments:["absent","off","on"]) func rehearsalSpeaksOnlyWhenItsListAsks(_ asked: String) throws {
    _ = NSApplication.shared
    let defaults = UserDefaults.standard, before = defaults.object(forKey:"voice")
    defaults.set(asked != "on",forKey:"voice")                    // The saved choice is the opposite and must not count.
    defer { defaults.set(before,forKey:"voice") }
    let app = App(), controller = app.controller, on = asked == "on"
    controller.hasMicrophone = { true }
    controller.microphoneAllowed = { true }
    app.confine(try Launch(voice:["off":false,"on":true][asked]).open(microphone:true))
    for control in [Loop.StartControl.bubble,.shortcut,.textField] { #expect(try controller.startsWithMicrophone(control) == on) }
    #expect(app.welcome.micStatus() == (on ? .authorized : .denied))
    #expect(!controller.credentials.available && defaults.object(forKey:"voice") as? Bool == !on)
    // The guard and the meter are the same with voice.
    let session = Loop(executor:TandemInput.Executor(testSink:CGEventPoster(sink:{ _ in })),log:Quiet())
    try controller.confineRehearsal(session)
    #expect(session.meter != nil && session.capture.confinement != nil)
    // The last check before the connection. No device means the real microphone, as Request.mic gives.
    #expect(Request.mic.makeDevice() == nil)
    if on { try session.checkMicrophone(Request.mic.makeDevice()) }
    else { #expect(throws:SessionIssue.microphonePermission) { try session.checkMicrophone(Request.mic.makeDevice()) } }
    try session.checkMicrophone(Request.text("").makeDevice())
    try Loop(executor:TandemInput.Executor(testSink:CGEventPoster(sink:{ _ in })),log:Quiet()).checkMicrophone(nil)     // The ordinary app.
}

@MainActor @Test(arguments:["blocked","text","number","null"]) func rehearsalRefusesVoiceItCannotGive(_ fault: String) throws {
    let launch = try Launch(voice:["blocked":true,"text":"true","number":2,"null":NSNull()][fault])
    if fault == "null" { #expect(try !launch.open(microphone:true).voice); return }
    let refused = #expect(throws:Rehearsal.Refused.self) { try launch.open(microphone:fault != "blocked") }
    #expect(refused?.reason == (fault == "blocked" ? "microphone" : "voice"))
    #expect(launch.row?["stage"] as? String == "refused" && launch.row?["reason"] as? String == refused?.reason)
}
#endif

// Preflight closes one capture after another. Each close has its own limit and its own answer.
@MainActor private final class Closes {
    var stops = [@MainActor () -> Void](), limits = [CheckedContinuation<Void,Never>](), finished = 0
    private(set) var session: CaptureProbe.Session!
    init(realClock:Bool = false) throws {
        var image:CVPixelBuffer?
        CVPixelBufferCreate(nil,1,1,kCVPixelFormatType_32BGRA,nil,&image)
        let shown = try #require(image)
        var env = CaptureProbe.Environment(open:{ _ in .init(image:shown,time:1,sample:nil) },read:{ .init() },
            stop:{ [unowned self] done in stops.append { done(self.works) } },loss:{ nil },pointer:{ nil },emit:{ _ in },
            mapping:Mapping(shotW:1,shotH:1,display:DisplayGeometry(id:1,x:0,y:0,widthPt:1,heightPt:1,scale:1)),window:1,bounds:.zero,windows:[1])
        if !realClock { env.closeLimit = { [unowned self] in await withCheckedContinuation { self.limits.append($0) } } }
        session = CaptureProbe.Session(env,limit:.seconds(60),stuck:nil)
    }
    func settle() async { for _ in 0..<40 { await Task.yield() } }
    // Opens a capture and starts closing it. The stop has not answered yet.
    func close() async throws -> Task<Void,Never> {
        let n = stops.count
        try #require(await session.open().0 != nil)
        let task = Task { await session.close(); finished += 1 }
        while stops.count == n || (!realTime && limits.count < stops.count) { await Task.yield() }
        return task
    }
    var realTime = false, works = true
}

// The system can answer that a stop failed. That is no confirmation, and nothing more starts.
@MainActor @Test(arguments:["close","loss","lossAnsweredFirst"]) func aFailedStopIsNotConfirmed(route:String) async throws {
    let c = try Closes()
    let first = try await c.close()
    c.stops[0](); await first.value
    #expect(c.session.lost == nil && c.session.stopConfirmed)
    c.works = false
    if route == "close" {
        let task = try await c.close()
        c.stops[1](); await task.value
    } else {
        try #require(await c.session.open().0 != nil)
        c.session.lose(.foreground)
        if route == "lossAnsweredFirst" { c.stops[1]() }
        let ending = Task { await c.session.end() }
        await c.settle()
        if route == "loss" { c.stops[1]() }
        await ending.value
    }
    let code = route == "close" ? CaptureProbe.Code.timeout : .foreground
    #expect(c.session.lost == code && !c.session.stopConfirmed && c.stops.count == 2)
    #expect(c.session.aborted(code).line.contains("streams-requested=2 stops=2 stop-confirmed=0 "))
    #expect(await c.session.open().0 == nil && c.stops.count == 2)
    c.limits.forEach { $0.resume() }
}

// The run is lost while a start is still under way. Only the stop made after that start counts.
@MainActor @Test(arguments:["during","after"],[true,false]) func theStopAfterALateStartAnswers(asked:String,works:Bool) {
    let s = CaptureProbe.Stopping()
    var asks = [CaptureProbe.Answer](), answers = [Bool]()
    s.begin()
    if asked == "during" {
        s.stop({ asks.append($0) },{ answers.append($0) })
        #expect(asks.count == 1)                                    // Told to stop in the same turn.
        asks[0](!works)
        #expect(answers.isEmpty)
    }
    s.started { asks.append($0) }
    if asked == "after" { #expect(asks.isEmpty); s.stop({ asks.append($0) },{ answers.append($0) }) }
    #expect(asks.count == (asked == "during" ? 2 : 1))
    asks.last?(works)
    #expect(answers == [works])
    s.started { asks.append($0) }
    #expect(asks.count == (asked == "during" ? 2 : 1))              // Never asked a third time.
}

@MainActor @Test(arguments:["timer","answer"]) func anEarlierCloseCannotEndALaterOne(late:String) async throws {
    let c = try Closes()
    for n in 1...6 {
        let task = try await c.close()
        // What an earlier close left behind arrives while this one is still under way.
        if n > 1 { if late == "timer" { c.limits[n-2].resume() } else { c.stops[n-2]() } }
        await c.settle()
        #expect(c.finished == n-1 && c.session.lost == nil, "Close \(n) ended early")
        c.stops[n-1]()
        await task.value
        #expect(c.finished == n && c.session.stopConfirmed)
    }
    // The next stop never answers. Its own limit ends the run, and nothing late repairs that.
    let task = try await c.close()
    await c.settle()
    #expect(c.finished == 6 && c.session.lost == nil)
    c.limits[6].resume()
    await task.value
    #expect(c.session.lost == .timeout && !c.session.stopConfirmed)
    // Ending the run after that waits for nothing more.
    var ended = false
    let ending = Task { await c.session.end(); ended = true }
    await c.settle()
    #expect(ended && c.limits.count == 7)
    if c.limits.count > 7 { c.limits[7].resume() }
    await ending.value
    c.stops[6]()
    #expect(c.session.aborted(.timeout).line == "ABORT timeout streams-requested=7 stops=7 stop-confirmed=0 pairs-before=0 not-evidence-about-pixels")
    if late == "timer" { c.limits[5].resume() } else { c.limits[..<6].forEach { $0.resume() } }
}

// The stop requests of the failed preflight, in milliseconds: 0, 278 and 516. The first
// close was answered long before its timer woke at about 520, four into the third close.
@MainActor @Test func theRecordedStopsDoNotTimeOut() async throws {
    let c = try Closes()
    var third: Task<Void,Never>?
    for n in 0..<3 {
        let task = try await c.close()
        if n < 2 { c.stops[n](); await task.value } else { third = task }
    }
    c.limits[0].resume()
    await c.settle()
    #expect(c.finished == 2 && c.session.lost == nil && c.session.stopConfirmed)
    c.limits[1].resume()
    await c.settle()
    #expect(c.finished == 2 && c.session.lost == nil)
    c.stops[2]()
    await third?.value
    #expect(c.finished == 3 && c.session.lost == nil && c.session.closes == 3)
    c.limits[2].resume()
    await c.session.end()
    #expect(c.session.lost == nil && c.session.stopConfirmed)
}

// A loss while a stop is under way ends the wait for that same stop at its own limit.
@MainActor @Test func aLossStillWaitsForItsStop() async throws {
    let c = try Closes()
    try #require(await c.session.open().0 != nil)
    c.session.lose(.foreground)
    #expect(c.stops.count == 1)                                     // Told to stop in the same turn.
    var ended = false
    let ending = Task { await c.session.end(); ended = true }
    await c.settle()
    #expect(!ended && c.limits.count == 1)
    c.stops[0]()
    await ending.value
    #expect(c.session.lost == .foreground && c.session.stopConfirmed)
    c.limits[0].resume()
}

// The shipped limit, on the real clock.
@MainActor @Test func aStopThatNeverAnswersTimesOut() async throws {
    let c = try Closes(realClock:true)
    c.realTime = true
    let start = ContinuousClock.now
    await (try c.close()).value
    #expect(c.session.lost == .timeout && !c.session.stopConfirmed)
    #expect(ContinuousClock.now - start >= .milliseconds(CaptureProbe.Limits.stop))
    await c.session.end()
}
