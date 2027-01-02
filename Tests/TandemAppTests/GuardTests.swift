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

// Offline. The rehearsal of run 14: a passed list, the real guard, meter, result file, executor and
// poster. The machine is invented and finished events go to a list.

private let files: pid_t = 501, mail: pid_t = 502, outside: pid_t = 900
private let good = String(repeating:"a",count:64)
private let body = "Hi Alex, I've attached the latest Orchid proposal and am free Friday from 2 to 3 PM."
private let press = Command.click(x:25,y:25,button:.left,count:1)
private func program(_ name: String) -> String { "/tmp/\(name).app/Contents/MacOS/\(name)" }

@MainActor final class GuardBench: Confinement.Machine {
    var live = [pid_t:Confinement.Running](), digest: String? = good, frontPID = mail
    var windows = [Confinement.Surface(number:11,pid:files,layer:23),.init(number:21,pid:mail,layer:23)]
    /// So many of the next lookups of Finch Files find it running, with no app record.
    var gap = 0
    /// A lookup that gives no answer at all.
    var silent: ((pid_t) throws -> Void)?
    var list: (() throws -> [Confinement.Surface])?
    init() {
        for (pid,start,name) in [(files,Int64(1_000_002),"Files"),(mail,2_000_002,"Mail")] {
            live[pid] = .init(started:start,bundleID:"local.tandem.mock." + name.lowercased(),executable:program(name),
                              stamp:.init(file:UInt64(pid),size:9,modified:500,changed:500))
        }
    }
    func digest(_ path: String) -> String? { digest }
    func name(_ pid: pid_t) -> String? { "Finch" }
    func front() -> pid_t? { frontPID }
    func keyboard() -> Confinement.Focus? { .init(pid:frontPID,window:frontPID == mail ? 21 : 11) }
    func hit(_ point: CGPoint) -> Confinement.Hit? { .init(window:21,windowPID:mail,elementPID:mail,role:"AXButton") }
    func pointer() -> CGPoint { CGPoint(x:25,y:25) }
    func isWebHelper(_ pid: pid_t, of owner: pid_t) -> Bool { false }
}

@MainActor final class GuardRun {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let bench = GuardBench(), clock = ManualClock(), rehearsal: Rehearsal, executor: TandemInput.Executor
    var events = [CGEvent](), onEvent: ((Int) -> Void)?, exits = [Int32]()
    var list: URL { folder.appendingPathComponent("launch.json") }
    init(scene: @escaping () -> Any? = { nil }) throws {
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        func row(_ pid: pid_t, _ name: String, _ second: Int, _ window: Int) -> Object {
            ["pid":Int(pid),"start_sec":second,"start_usec":2,"bundle_id":"local.tandem.mock." + name.lowercased(),"executable":program(name),
             "sha256":good,"windows":[["number":window,"layer":23,"bounds":[0,0,100,100]] as Object]]
        }
        let file: Object = ["contract":2,"screens":1,"prior_usd":0,"covers":["pid":500,"layer":22] as Object,
                            "processes":[row(files,"Files",1,11),row(mail,"Mail",2,21)]]
        let url = folder.appendingPathComponent("launch.json")
        try JSONSerialization.data(withJSONObject:file).write(to:url)
        rehearsal = try guardedRehearsal(url,bench,clock,scene)
        final class Box { weak var run: GuardRun? }
        let box = Box(), poster = CGEventPoster(sink:{ box.run?.post($0) })
        executor = TandemInput.Executor(testSink:poster)
        executor.confine(rehearsal.confinement)
        box.run = self
        rehearsal.leave = { [weak self] in self?.exits.append($0) }
        rehearsal.leaveHung = { _ in }           // A slow test machine must not end the test process.
    }
    private func post(_ event: CGEvent) {
        events.append(event)
        onEvent?(events.count { $0.type == .keyDown })
    }
    /// The text of every key press, in order.
    var text: String {
        events.filter { $0.type == .keyDown }.map { event in
            var units = [UniChar](repeating:0,count:20), count = 0
            event.keyboardGetUnicodeString(maxStringLength:20,actualStringLength:&count,unicodeString:&units)
            return String(utf16CodeUnits:units,count:count)
        }.joined()
    }
    func run(_ command: Command) async throws {
        let display = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
        try await executor.execute(command,mapping:Mapping(shotW:100,shotH:100,display:display),ticket:executor.generation)
    }
    var row: Object? { (try? Data(contentsOf:Rehearsal.result(list))).flatMap { try? JSONSerialization.jsonObject(with:$0) as? Object } }
}

@MainActor private func typeTheDraft(_ run: GuardRun, missing: Int) async throws {
    #expect(body.count == 84)
    try run.rehearsal.meter.connect()
    // The watch is not started: its hang limit counts real time, and parallel tests share this thread.
    // Every key press and release makes the same list check.
    run.onEvent = { if $0 == 62 && run.events.last?.type == .keyDown { run.bench.gap = missing } }
    try await run.run(.type(body))
    // Each character once and in order.
    #expect(run.text == body && run.events.count == 168 && run.executor.postedCharacters == 84)
    #expect(run.bench.gap == 0 && run.executor.heldCount == 0)
    #expect(!run.rehearsal.over && run.rehearsal.confinement.ended == nil && run.row?["stage"] as? String == "session")
    run.onEvent = nil
}

// The failing case. After character 62 macOS has no app record of a running practice app, for one lookup or a few.
@MainActor @Test(arguments:[1,8]) func guardMissingAppRecordDoesNotStopTyping(_ lookups: Int) async throws {
    let run = try GuardRun()
    try await typeTheDraft(run,missing:lookups)
    run.rehearsal.end(.ended,"session-over")
}

// The success control: the same draft with every lookup answered.
@MainActor @Test func guardTypesTheWholeDraftOnce() async throws {
    let run = try GuardRun()
    try await typeTheDraft(run,missing:0)
    run.rehearsal.end(.ended,"session-over")
}

// The next ordinary request after a missing record: a click, more text, an image and a paid request.
@MainActor @Test func guardNextRequestWorksAfterAMissingRecord() async throws {
    let run = try GuardRun()
    try await typeTheDraft(run,missing:1)
    run.events = []
    try await run.run(press)
    try await run.run(.type("Thanks"))
    try run.rehearsal.confinement.checkCapture()
    try run.rehearsal.meter.request()
    #expect(run.text == "Thanks" && run.events.count == 15 && run.row?["requests"] as? Int == 1)
    run.rehearsal.end(.ended,"session-over")
}
#endif
