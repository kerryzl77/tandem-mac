#if DEBUG
import AppKit
import TandemCapture
import TandemCore
import TandemInput
import TandemLive

/// One confined launch: `--confine /ABS/RUN/launch.json`. It holds the list, the meter and the result
/// file, and ends the process when any of them says so. The contract is LAUNCH.md in the rehearsal folder.
@MainActor final class Rehearsal {
    nonisolated enum Stage: String {
        case ready, session, ended, refused, spending, aborted
        var code: Int32 { switch self { case .refused: 2; case .spending: 3; case .aborted: 4; default: 0 } }
    }
    struct Refused: Error, CustomStringConvertible { let reason: String, detail: String; var description: String { reason + ": " + detail } }

    let confinement: Confinement
    let meter: RehearsalMeter
    let memory: URL
    /// The list asks for the microphone with `"voice": true`. Otherwise the run is typed only.
    var voice: Bool { meter.voice }
    private let file: URL, scene: () -> CaptureProbe.Loss?, why = Why()
    private var watch: CaptureProbe.Watch?
    private(set) var stage = Stage.ready
    private(set) var over = false
    var stopSession: () -> Void = {}
    var sessionOpen: () -> Bool = { false }
    var leave: (Int32) -> Void = { exit($0) }
    var leaveHung: @Sendable (Int32) -> Void = { _exit($0) }     // Runs on another thread.

    /// The Welcome window: above the practice apps at 23 and the covers at 22, below the bubble at 25.
    static let level = NSWindow.Level(24)
    static func result(_ list: URL) -> URL { list.appendingPathExtension("rehearsal.json") }

    /// Throws `Refused` before any key, connection, image or input. An earlier result file is never touched.
    /// `passed` throws unless this app's capture check passed for exactly this list. It returns the
    /// shared check of covers, screens, processes, windows and front app.
    init(list: URL, machine: any Confinement.Machine, clock: any SessionClock = SystemSessionClock(),
         memory asked: String? = ProcessInfo.processInfo.environment["TANDEM_MEMORY_DIR"], permitted: () -> Bool, microphone: () -> Bool = { false }, passed: (Data) throws -> () -> CaptureProbe.Loss?) throws {
        file = Self.result(list)
        let file = file
        guard !FileManager.default.fileExists(atPath:file.path) else { throw Refused(reason:"used",detail:"This list already has a result.") }
        func refuse(_ reason: String, _ detail: String) -> Refused {
            try? Self.write(file,.refused,reason,[:])
            return Refused(reason:reason,detail:detail)
        }
        guard let data = try? Data(contentsOf:list) else { throw refuse("unreadable","The list cannot be read.") }
        struct Extra: Decodable { let prior_usd: Double }
        struct Speech: Decodable { let voice: Bool? }
        struct Ceiling: Decodable { let limit_usd: Double? }
        guard let speech = try? JSONDecoder().decode(Speech.self,from:data) else { throw refuse("voice","It must be true, false or absent.") }
        guard let named = try? JSONDecoder().decode(Ceiling.self,from:data), case let limit = named.limit_usd ?? RehearsalMeter.usual,
              limit > 0, limit <= RehearsalMeter.most else { throw refuse("limit_usd","It must be above 0 and at most 10, or absent for 3.50.") }
        var save: ((RehearsalMeter.Totals) throws -> Void)?
        guard let prior = try? JSONDecoder().decode(Extra.self,from:data).prior_usd,
              let meter = RehearsalMeter(prior:prior,limit:limit,voice:speech.voice == true,clock:clock,save:{ try save?($0) }) else {
            throw refuse("prior_usd","It must be a number from 0 to the limit.")
        }
        struct Layers: Decodable {
            struct Layer: Decodable { let layer: Int }
            struct Process: Decodable { let windows: [Layer] }
            let covers: Layer, processes: [Process]
        }
        guard let shown = try? JSONDecoder().decode(Layers.self,from:data),
              ([shown.covers] + shown.processes.flatMap(\.windows)).allSatisfy({ $0.layer < Self.level.rawValue }) else {
            throw refuse("layers","The covers and practice windows must be listed below level 24.")
        }
        do { scene = try passed(data) } catch { throw refuse("preflight","There is no passed capture check for this app and this list.") }
        guard permitted() else { throw refuse("permission","Screen Recording, Accessibility or Input Monitoring is off for this build.") }
        // macOS would ask in a window under the covers, and that window would end the run.
        guard !meter.voice || microphone() else { throw refuse("microphone","The list asks for voice, but this build may not use a microphone or none is connected.") }
        do { confinement = try Confinement.read(data,machine:machine) } catch { throw refuse("list",String(describing:error)) }
        do { memory = try Self.memoryFolder(list,asked:asked) }
        catch { throw refuse("memory","The memory folder must be new or empty, and inside the folder of the list.") }
        self.meter = meter
        do { try Self.write(file,.ready,"",meter.current().row) }
        catch { throw Refused(reason:"file-not-written",detail:"The result file cannot be written.") }
        save = { [weak self] totals in
            guard let self else { return }
            if totals.connections > 0, stage == .ready { stage = .session }
            try Self.write(self.file,stage,"",totals.row.merging(details) { $1 })
        }
        let limits = confinement
        meter.allowed = { try limits.verify() }
        meter.onStop = { [weak self] in self?.end(.spending,$0.rawValue) }
        limits.onEnd = { [weak self] in self?.lost(self?.confinement.loss) }
    }

    /// Why the guard ended the run, in fixed codes and small numbers. The first one stays. It is kept the moment
    /// it is noticed, so the second thread can still write it if the main one hangs before the file is written.
    final class Why: @unchecked Sendable {
        private let lock = NSLock()
        private var first: [String:Int] = [:], cause: String?
        func set(_ loss: GuardLoss, _ numbers: [String:Int]) {
            lock.withLock { if cause == nil { cause = loss.cause.rawValue; first = numbers } }
        }
        var row: Object { lock.withLock { cause.map { (first as Object).merging(["cause":$0]) { $1 } } ?? [:] } }
    }
    private func lost(_ loss: GuardLoss?) {
        if let loss, !over {
            var numbers = ["checks":confinement.checks,"since_good_ms":Int((ContinuousClock.now - confinement.lastGood) / .milliseconds(1))]
            numbers["cause_entry"] = loss.entry
            numbers["cause_dx"] = loss.dx
            numbers["cause_dy"] = loss.dy
            why.set(loss,numbers)
        }
        end(.aborted,"guard-lost")
    }
    // `bundle_misses` is written whether or not the run ended, and is absent when there were none.
    private var details: Object {
        var row = why.row
        if confinement.bundleMisses > 0 { row["bundle_misses"] = confinement.bundleMisses }
        return row
    }

    /// `memory` beside the list, or the folder asked for if it is really inside the list's folder. It must be
    /// new or empty. Links are followed first, so a link to the owner's folder fails here.
    static func memoryFolder(_ list: URL, asked: String?, owner: URL = Controller.ownerMemory) throws -> URL {
        let files = FileManager.default, wrong = Failure("memory folder")
        func real(_ path: String) -> String? { realpath(path,nil).map { found in defer { free(found) }; return String(cString:found) } }
        guard let run = real(list.deletingLastPathComponent().path) else { throw wrong }
        let path = asked.flatMap { $0.isEmpty ? nil : $0 } ?? run + "/memory"
        guard path.hasPrefix("/") else { throw wrong }
        let url = URL(fileURLWithPath:path)
        // The real path of a folder, or the one it would have in its real parent.
        func place(_ url: URL) -> String? {
            real(url.path) ?? real(url.deletingLastPathComponent().path).map { $0 + "/" + url.lastPathComponent }
        }
        guard !["..","."].contains(url.lastPathComponent), let folder = place(url) else { throw wrong }
        let kept = (place(owner) ?? owner.path).lowercased()
        guard folder.hasPrefix(run + "/"), folder.lowercased() != kept, !folder.lowercased().hasPrefix(kept + "/") else { throw wrong }
        if real(folder) == nil { try files.createDirectory(atPath:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700]) }
        guard try files.contentsOfDirectory(atPath:folder).isEmpty else { throw wrong }
        return URL(fileURLWithPath:folder,isDirectory:true)
    }

    private static func write(_ file: URL, _ stage: Stage, _ reason: String, _ totals: Object) throws {
        var row = totals
        row["stage"] = stage.rawValue
        row["reason"] = reason
        row["tandem_pid"] = Int(getpid())
        try JSONSerialization.data(withJSONObject:row,options:.sortedKeys).write(to:file,options:.atomic)
    }

    /// The capture check's own watch: now, then every 20 ms, with its second thread behind it. A main
    /// thread that hangs for 300 ms ends the run too. Called before any session can start.
    func start() {
        let file = file, leave = leaveHung, why = why
        watch = CaptureProbe.Watch(check:{ [weak self] in self?.look() },
            lost:{ [weak self] in self?.end(.aborted,$0.rawValue) },
            stuck:{ leave(Self.stuck(file,$0,why:why.row)) })
        watch?.start()
    }
    private func look() -> CaptureProbe.Code? {
        guard !over else { return nil }
        if let found = scene() {
            if let detail = found.detail { lost(detail) }
            return found.code
        }
        guard (try? confinement.verify()) != nil else { return .guarding }
        try? meter.tick()          // It ends the run by itself.
        return nil
    }
    // On another thread, when the main one no longer answers. The last total on disk stays.
    nonisolated static func stuck(_ file: URL, _ line: String, why: Object = [:]) -> Int32 {
        var row = (try? Data(contentsOf:file)).flatMap { try? JSONSerialization.jsonObject(with:$0) as? Object } ?? [:]
        var stage = (row["stage"] as? String).flatMap(Stage.init) ?? .ready
        if stage == .ready || stage == .session {
            stage = .aborted
            row["stage"] = stage.rawValue
            row["reason"] = line.split(separator:" ").dropFirst().first.map(String.init) ?? "timeout"
            row.merge(why) { $1 }
            try? JSONSerialization.data(withJSONObject:row,options:.sortedKeys).write(to:file,options:.atomic)
        }
        return stage.code
    }

    /// Images, input and paid requests are refused from this line on. The caller may be halfway through a
    /// post or a request, so the session is stopped in the next turn. The process leaves once the session
    /// has closed its stream and released held input, or after 400 ms.
    func end(_ stage: Stage, _ reason: String) {
        guard !over else { return }
        over = true
        self.stage = stage
        confinement.halt()
        meter.halt()
        try? Self.write(file,stage,reason,meter.current().row.merging(details) { $1 })
        Task { @MainActor in
            stopSession()
            for _ in 0..<40 where sessionOpen() { try? await Task.sleep(for:.milliseconds(10)) }
            try? Self.write(file,stage,reason,meter.current(closed:true).row.merging(details) { $1 })
            watch?.finish()
            leave(stage.code)
        }
    }
}
#endif
