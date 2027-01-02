#if DEBUG
import AppKit
import ClockSupport
import Testing
@testable import TandemInput
@testable import TandemCapture
@testable import TandemCore
@testable import TandemLive
@testable import TandemSession
@testable import TandemApp

private let files: pid_t = 501, mail: pid_t = 502, outside: pid_t = 900, cover: pid_t = 500

extension GuardBench {
    func running(_ pid: pid_t) throws -> Confinement.Running? {
        try silent?(pid)
        guard gap > 0, pid == files else { return live[pid] }
        gap -= 1
        var found = live[pid]
        found?.bundleID = nil
        return found
    }
    func onScreen() throws -> [Confinement.Surface] { try list?() ?? windows }
}
@MainActor func guardedRehearsal(_ list: URL, _ bench: GuardBench, _ clock: ManualClock, _ scene: @escaping () -> Any?) throws -> Rehearsal {
    try Rehearsal(list:list,machine:bench,clock:clock,memory:nil,permitted:{ true }) { _ in { scene() as? CaptureProbe.Loss } }
}

// What can be wrong with a listed process, and the code each must give.
private let losses: [(GuardCause,@MainActor (GuardBench) -> Void)] = [
    (.listProcessGone,{ $0.live[files] = nil }),
    (.listProcessReplaced,{ $0.live[files]?.started += 1 }),
    (.listPathChanged,{ $0.live[files]?.executable = "/tmp/Other" }),
    (.listBundleChanged,{ $0.live[files]?.bundleID = "local.tandem.mock.other" }),
    (.listFileChanged,{ $0.live[files]?.stamp.changed = 9; $0.digest = String(repeating:"b",count:64) }),
    (.listDigestUnreadable,{ $0.live[files]?.stamp.changed = 9; $0.digest = nil }),
    (.listProcessUnreadable,{ $0.silent = { if $0 == files { throw Confinement.Unread(.listProcessUnreadable) } } }),
    (.listPathUnreadable,{ $0.silent = { if $0 == files { throw Confinement.Unread(.listPathUnreadable) } } }),
    (.listFileUnreadable,{ $0.silent = { if $0 == files { throw Confinement.Unread(.listFileUnreadable) } } }),
]

@MainActor private func frame(_ capture: Capture) throws -> CVPixelBuffer {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil,capture.width,capture.height,kCVPixelFormatType_32BGRA,nil,&made)
    return try #require(made)
}

// The unsafe neighbors. Each ends the run at the first check, mid message, also while an app record is missing.
// Nothing is typed, captured or charged afterwards, and putting everything back does not resume it.
@MainActor @Test(arguments:0..<13,[false,true]) func guardDifferenceEndsAtOnce(_ n: Int, _ recordMissing: Bool) async throws {
    var scene: CaptureProbe.Loss?
    let run = try GuardRun(scene:{ scene }), limits = run.rehearsal.confinement, meter = run.rehearsal.meter
    let capture = Capture(), image = try frame(capture)
    capture.confinement = limits
    capture.receive(image,time:1)
    _ = try capture.buffer()
    try meter.connect()
    if n > 10 { run.rehearsal.start() }
    let elsewhere: [(GuardCause,@MainActor () -> Void)] = [
        (.captureWindowGone,{ run.bench.windows.remove(at:0); _ = try? capture.buffer() }),
        (.keyWindowsUnreadable,{ run.bench.list = { throw Confinement.Unread(.captureWindowsUnreadable) } }),
        (.coverMoved,{ scene = .init(.guarding,.init(.coverMoved,entry:0,dx:-841,dy:0)) }),
        (.coverMissing,{ scene = .init(.guarding,.init(.coverMissing,entry:0)) }),
    ]
    let cause = n < 9 ? losses[n].0 : elsewhere[n - 9].0
    // The bundle ID cannot be both missing and different, so there the other app's record is missing.
    let missing = recordMissing ? (cause == .listBundleChanged ? mail : files) : nil
    run.onEvent = {
        guard $0 == 62, run.events.last?.type == .keyDown else { return }
        if n < 9 { losses[n].1(run.bench) } else { elsewhere[n - 9].1() }
        if let missing { run.bench.live[missing]?.bundleID = nil }
    }
    await #expect(throws:(any Error).self) {
        try await run.run(.type(String(repeating:"abcd",count:21)))
        // The watch looks every 20 ms, and this message takes less. It must end before the next one.
        for _ in 0..<400 where !run.rehearsal.over { try await Task.sleep(for:.milliseconds(5)) }
        try await run.run(.type("e"))
    }
    if n < 11 { #expect(run.text.count == 62 && run.events.count == 124) }     // Its release still goes out.
    #expect(!run.text.contains("e") && run.executor.heldCount == 0)
    #expect(run.rehearsal.over && limits.ended != nil && meter.stopped != nil)
    #expect(run.row?["stage"] as? String == "aborted" && run.row?["reason"] as? String == "guard-lost" && run.row?["cause"] as? String == cause.rawValue)
    let posted = run.events.count
    run.bench.live = GuardBench().live
    run.bench.windows = GuardBench().windows
    run.bench.digest = String(repeating:"a",count:64)
    run.bench.silent = nil; run.bench.list = nil; scene = nil
    await #expect(throws:Confinement.Refusal.self) { try await run.run(.type("a")) }
    #expect(throws:Confinement.Refusal.self) { try capture.buffer() }
    #expect(throws:(any Error).self) { try meter.request() }
    #expect(run.events.count == posted && run.row?["requests"] as? Int == 0 && run.row?["cause"] as? String == cause.rawValue)
}

// The list is stricter at the start: there every app needs its record.
@MainActor @Test func guardStartNeedsEveryAppRecord() throws {
    let bench = GuardBench(), good = String(repeating:"a",count:64)
    let pins = bench.live.map { Confinement.Pin(pid:$0,started:$1.started,bundleID:$1.bundleID!,executable:$1.executable,sha256:good,windows:[$0 == files ? 11 : 21]) }
    _ = try Confinement(pins,machine:bench)
    bench.gap = 1
    #expect(throws:Confinement.Refusal.self) { try Confinement(pins,machine:bench) }
}

// MARK: Every way to lose the guard

private let screen = DisplayGeometry(id:1,x:0,y:0,widthPt:1920,heightPt:1080,scale:2)
private let second = DisplayGeometry(id:2,x:-1920,y:0,widthPt:1920,heightPt:1080,scale:2)
@MainActor private func launch() throws -> CaptureProbe.Launch {
    let file: Object = ["contract":2,"screens":2,"covers":["pid":500,"start_sec":5,"start_usec":0,"layer":22,"windows":[71,72]] as Object,
        "processes":[["pid":501,"start_sec":1,"start_usec":2,"windows":[["number":11,"layer":23,"bounds":[0,0,9,9]] as Object]] as Object,
                     ["pid":502,"start_sec":2,"start_usec":2,"windows":[["number":21,"layer":23,"bounds":[20,20,90,90]] as Object]] as Object],
        "target":["pid":502,"window":21,"point":[30,30],"control":[25,25,10,10]] as Object]
    return try .read(JSONSerialization.data(withJSONObject:file))
}
private func scene() -> CaptureProbe.Scene {
    var s = CaptureProbe.Scene()
    s.front = mail; s.at = 21
    s.windows = [71:.init(owner:cover,layer:22,bounds:CGRect(x:0,y:0,width:1920,height:1080)),
                 72:.init(owner:cover,layer:22,bounds:CGRect(x:-1920,y:0,width:1920,height:1080)),
                 11:.init(owner:files,layer:23,bounds:CGRect(x:0,y:0,width:9,height:9)),
                 21:.init(owner:mail,layer:23,bounds:CGRect(x:20,y:20,width:90,height:90))]
    s.started = [cover:5_000_000,files:1_000_002,mail:2_000_002]
    s.displays = [screen,second]
    return s
}

@MainActor @Test func guardHasOneCodeForEachLoss() throws {
    var seen = [GuardCause:Int]()
    func saw(_ loss: GuardLoss?) { if let loss { seen[loss.cause,default:0] += 1 } else { Issue.record("no cause") } }
    // The watch, in both launches.
    let list = try launch()
    let scenes: [(GuardLoss,(inout CaptureProbe.Scene) -> Void)] = [
        (.init(.windowsUnreadable),{ $0.unlisted = true; $0.windows = [:] }),
        (.init(.coverProcessUnreadable),{ $0.started[cover] = nil; $0.unread = [cover] }),
        (.init(.coverProcessGone),{ $0.started[cover] = nil }),
        (.init(.coverProcessReplaced),{ $0.started[cover] = 6 }),
        (.init(.appProcessUnreadable,entry:0),{ $0.started[files] = nil; $0.unread = [files] }),
        (.init(.appProcessGone,entry:1),{ $0.started[mail] = nil }),
        (.init(.appProcessReplaced,entry:0),{ $0.started[files] = 6 }),
        (.init(.coverMissing,entry:1),{ $0.windows[72] = nil }),
        (.init(.coverOwner,entry:0),{ $0.windows[71] = .init(owner:outside,layer:22,bounds:$0.windows[71]!.bounds) }),
        (.init(.coverLayer,entry:0),{ $0.windows[71] = .init(owner:cover,layer:0,bounds:$0.windows[71]!.bounds) }),
        // Run 12: the main cover slid 841 points to the left.
        (.init(.coverMoved,entry:0,dx:-841,dy:0),{ $0.windows[71] = .init(owner:cover,layer:22,bounds:CGRect(x:-841,y:0,width:1920,height:1080)) }),
    ]
    for role in [CaptureProbe.Role.preflight,.rehearsal(own:getpid())] {
        #expect(list.loss(scene(),displays:[screen,second],role:role) == nil)
        for (expected,change) in scenes {
            var s = scene()
            change(&s)
            let loss = try #require(list.loss(s,displays:[screen,second],role:role))
            #expect(loss.code == .guarding && loss.detail == expected)
            if case .rehearsal = role { saw(loss.detail) }
        }
    }
    // The list, before images, events and requests.
    for (cause,change) in losses {
        let run = try GuardRun(), limits = run.rehearsal.confinement
        change(run.bench)
        #expect(throws:Confinement.Refusal.self) { try limits.verify() }
        #expect(limits.loss == GuardLoss(cause,entry:0))
        saw(limits.loss)
    }
    let offers: [(GuardCause,(inout [Confinement.Surface]) -> Void)] = [
        (.shareOwner,{ $0[0].pid = outside }),(.shareOwnerUnreadable,{ $0[0].pid = 0 }),(.shareMissing,{ $0.remove(at:0) })]
    for (cause,change) in offers {
        let run = try GuardRun(), limits = run.rehearsal.confinement
        var offered = run.bench.windows
        change(&offered)
        #expect(throws:Confinement.Refusal.self) { try limits.capturable(offered) }
        #expect(limits.loss == GuardLoss(cause,entry:0))
        saw(limits.loss)
    }
    for cause in [GuardCause.captureWindowGone,.captureWindowsUnreadable,.keyWindowsUnreadable] {
        let run = try GuardRun(), limits = run.rehearsal.confinement
        if cause == .captureWindowGone { run.bench.windows.remove(at:1) }
        else { run.bench.list = { throw Confinement.Unread(.captureWindowsUnreadable) } }
        if cause == .keyWindowsUnreadable { #expect(throws:Confinement.Refusal.self) { try limits.admit(OSEvent(.keyDown,key:"unicode",text:"a"),flags:0) } }
        else { #expect(throws:Confinement.Refusal.self) { try limits.checkCapture() } }
        #expect(limits.loss?.cause == cause)
        saw(limits.loss)
    }
    #expect(Set(seen.keys) == Set(GuardCause.allCases) && seen.values.allSatisfy { $0 == 1 })
}

// MARK: The files

@MainActor @Test(arguments:["moved","quiet"]) func guardWatchWritesItsCause(_ route: String) async throws {
    var asked = 0
    let run = try GuardRun(scene:{ asked += 1; return route == "moved" && asked > 3 ? CaptureProbe.Loss(.guarding,.init(.coverMoved,entry:0,dx:-841,dy:0)) : nil })
    if route == "quiet" { run.bench.gap = 2 }        // The record is missing twice and the run goes on.
    run.rehearsal.start()
    for _ in 0..<400 where !run.rehearsal.over && asked < 8 { try await Task.sleep(for:.milliseconds(5)) }
    if route == "quiet" { #expect(!run.rehearsal.over); run.rehearsal.end(.ended,"session-over") }
    for _ in 0..<400 where run.exits.isEmpty { try await Task.sleep(for:.milliseconds(5)) }
    let row = try #require(run.row), new = Set(row.keys).subtracting(RehearsalMeter.Totals().row.keys).subtracting(["stage","reason","tandem_pid"])
    #expect(run.exits == [route == "quiet" ? 0 : 4])
    if route == "quiet" { #expect(new == ["bundle_misses"] && row["bundle_misses"] as? Int == 2); return }
    #expect(new == ["cause","cause_entry","cause_dx","cause_dy","checks","since_good_ms"])
    #expect(row["reason"] as? String == "guard-lost" && row["cause"] as? String == "cover-moved")
    #expect(row["cause_dx"] as? Int == -841 && row["cause_dy"] as? Int == 0 && row["checks"] as? Int == 3 && row["since_good_ms"] is Int)
}

// The main thread hangs right after the loss, before the file has it. The second thread still writes the cause.
@MainActor @Test func guardCauseSurvivesAHang() throws {
    let run = try GuardRun(), why = Rehearsal.Why(), file = Rehearsal.result(run.list)
    #expect(why.row.isEmpty)
    why.set(.init(.coverMoved),["cause_dx":-841])
    why.set(.init(.coverMissing),[:])
    #expect(Rehearsal.stuck(file,CaptureProbe.Watch.line(.guarding),why:why.row) == 4)
    #expect(run.row?["reason"] as? String == "guard-lost" && run.row?["cause"] as? String == "cover-moved" && run.row?["cause_dx"] as? Int == -841)
    #expect(run.row?["total_usd"] as? Double == 0)
}

@MainActor @Test func guardPreflightFilesKeepTheirReaders() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), data = Data("list".utf8)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    let lost = folder.appendingPathComponent("lost.json"), fine = folder.appendingPathComponent("fine.json")
    let line = "ABORT guard-lost streams-requested=23 stops=23 stop-confirmed=1 pairs-before=44 not-evidence-about-pixels"
    let one = try #require(CaptureProbe.Log(lost,data,cdhash:"c0"))
    one.lost(.init(.coverMoved,entry:0,dx:-841,dy:0))
    one.lost(.init(.coverMissing))
    one.finish(line,4)
    #expect(try String(contentsOf:lost.appendingPathExtension("preflight.log"),encoding:.utf8) == "cause=cover-moved entry=0 dx=-841 dy=0\n\(line)\n")
    let row = try #require(try JSONSerialization.jsonObject(with:Data(contentsOf:CaptureProbe.resultURL(lost))) as? Object)
    #expect(row["line"] as? String == line && row["exit"] as? Int == 4 && row["cause"] as? String == "cover-moved" && row["cause_dx"] as? Int == -841)
    #expect(throws:CaptureProbe.NoPass.notPass) { try CaptureProbe.requirePass(for:data,at:lost,cdhash:"c0") }
    try #require(CaptureProbe.Log(fine,data,cdhash:"c0")).finish("PASS main: 1/1",0)
    try CaptureProbe.requirePass(for:data,at:fine,cdhash:"c0")
    let pass = try #require(try JSONSerialization.jsonObject(with:Data(contentsOf:CaptureProbe.resultURL(fine))) as? Object)
    #expect(Set(pass.keys) == ["contract","line","exit","cdhash","launch_sha256"])
}

@Test func guardReadsStartTimes() {
    #expect(Kernel.start(99_999_999) == .gone)
    if case .at(let time) = Kernel.start(getpid()) { #expect(time > 0) } else { Issue.record("own start time") }
}
#endif
