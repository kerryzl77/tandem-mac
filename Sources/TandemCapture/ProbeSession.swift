#if DEBUG || CAPTURE_PROBE
import CoreGraphics
import CoreVideo
import Foundation
import ScreenCaptureKit
import TandemInput

/// Measures whether the stream frame and fresh stills agree. Test builds only.
/// The first lost condition ends the run: nothing new starts and the stream is stopped.
package enum CaptureProbe {
    package static let marker = "tandem-capture-probe"

    package enum Code: String, CaseIterable, Sendable {
        case foreground = "foreground-lost", guarding = "guard-lost", window = "window-changed"
        case displays = "displays-changed", excluded = "excluded-app", timeout = "timeout", signal = "signal"
    }

    /// The two points inside Capture.start where it asks before going on.
    package enum Stage { case filter(windows:[UInt32]), start }
    package typealias Gate = @MainActor (Stage) throws -> Void
    package typealias Answer = @MainActor (Bool) -> Void

    /// A stop asked for while its start is still under way settles nothing: the stream can come up
    /// afterwards. The stop made once that start is over answers for both.
    @MainActor final class Stopping {
        private var starting = false, late:Answer?
        func begin() { starting = true }
        func stop(_ ask:(@escaping Answer) -> Void, _ done:@escaping Answer) {
            guard starting else { ask(done); return }
            late = done
            ask { _ in }
        }
        func started(_ ask:(@escaping Answer) -> Void) {
            starting = false
            if let done = late { late = nil; ask(done) }
        }
    }

    package enum Limits {
        package static let tick = 20, stuck = 300, stop = 500, call = 5000   // Milliseconds
    }

    // Runs on its own thread. It covers a blocked main thread and a stop that never returns.
    final class Deadman: @unchecked Sendable {
        private let lock = NSLock(), timer:DispatchSourceTimer, action:@Sendable (String) -> Void
        private var beat = DispatchTime.now().uptimeNanoseconds, end:UInt64?, code = Code.timeout, over = false
        init(_ action:@escaping @Sendable (String) -> Void) {
            self.action = action
            timer = DispatchSource.makeTimerSource(queue:DispatchQueue(label:"tandem.probe.deadman",qos:.userInteractive))
            timer.setEventHandler { [weak self] in self?.look() }
            timer.schedule(deadline:.now(),repeating:.milliseconds(Limits.tick),leeway:.milliseconds(2))
            timer.resume()
        }
        func alive() { lock.withLock { beat = DispatchTime.now().uptimeNanoseconds } }
        func lost(_ c:Code) { lock.withLock { code = c; if end == nil { end = DispatchTime.now().uptimeNanoseconds + UInt64(Limits.stop)*1_000_000 } } }
        func finish() { lock.withLock { over = true }; timer.cancel() }
        private func look() {
            let fire:Code? = lock.withLock {
                let now = DispatchTime.now().uptimeNanoseconds
                // After a loss the process has its full stop time, even if stopping keeps the main thread busy.
                guard !over, now > (end ?? beat+UInt64(Limits.stuck)*1_000_000) else { return nil }
                over = true
                return code
            }
            if let fire { timer.cancel(); action(Watch.line(fire)) }
        }
    }

    /// Checks every 20 ms on the main actor, with a second thread behind it. Both launches use this one.
    @MainActor package final class Watch {
        package private(set) var lost:Code?
        private let look:() -> Code?, onLoss:(Code) -> Void, stuck:(@Sendable (String) -> Void)?
        private var deadman:Deadman?, task:Task<Void,Never>?, ended = false

        /// `check` says what is lost now, or nil. `lost` runs once, in the turn that notices. The process must
        /// end within Limits.stop; otherwise, or if the main thread hangs, `stuck` gets the final line on another thread.
        package init(check:@escaping () -> Code?, lost:@escaping (Code) -> Void, stuck:(@Sendable (String) -> Void)?) {
            look = check; onLoss = lost; self.stuck = stuck
        }
        package nonisolated static func line(_ code:Code) -> String { "ABORT \(code.rawValue) stop-confirmed=0 not-evidence-about-pixels" }

        package func lose(_ code:Code) {
            guard lost == nil, !ended else { return }
            lost = code
            deadman?.lost(code)
            onLoss(code)
        }
        @discardableResult package func check() -> Bool {
            if lost == nil, let code = look() { lose(code) }
            return lost == nil
        }
        @discardableResult package func start() -> Bool {
            deadman = stuck.map(Deadman.init)
            let fine = check()
            deadman?.alive()
            task = Task { @MainActor [weak self] in
                while let self, !self.ended {
                    self.check(); self.deadman?.alive()
                    try? await Task.sleep(for:.milliseconds(Limits.tick))
                }
            }
            return fine
        }
        /// Only when nothing is captured any more.
        package func finish() { ended = true; task?.cancel(); deadman?.finish() }
    }

    @MainActor package final class Session {
        let env:Environment
        private var watch:Watch!
        package var lost:Code? { watch.lost }
        private(set) var opens = 0, closes = 0, stopConfirmed = true, completed = 0
        private var begun:ContinuousClock.Instant?
        private var resume:(() -> Void)?, needsClose = false, closed:(() -> Void)?
        private var closing:Int?       // The number of the close under way. An earlier close's timer or callback cannot end it.

        /// `stuck` must write its line and end the process. It may run on another thread.
        package init(_ env:Environment, limit:Duration, stuck:(@Sendable (String) -> Void)?) {
            self.env = env
            watch = Watch(check:{ [weak self] in
                if let code = env.loss() { return code }
                if let begun = self?.begun, ContinuousClock.now - begun > limit { return .timeout }
                return nil
            },lost:{ [weak self] _ in
                // Nothing starts afterwards, and the stream is told to stop in this same turn.
                guard let self else { return }
                self.beginClose()
                let r = self.resume; self.resume = nil; r?()
            },stuck:stuck)
        }
        package func lose(_ code:Code) { watch.lose(code) }
        @discardableResult func check() -> Bool { watch.check() }
        func begin() { begun = .now; watch.start() }
        func end() async { _ = await waitClosed(); watch.finish() }

        private final class Box<T> { var value:T?, open = true }
        // Returns nil as soon as the run is lost, even if the operation never returns.
        // A late result is dropped here without being looked at.
        func call<T>(limit:Int?, _ op:@escaping @MainActor () async -> T?) async -> T? {
            guard check() else { return nil }
            let box = Box<T>()
            await withCheckedContinuation { (c:CheckedContinuation<Void,Never>) in
                @MainActor func finish() { if box.open { box.open = false; resume = nil; c.resume() } }
                resume = finish
                Task { @MainActor in
                    // Checked again in the same turn that starts the system call.
                    guard box.open, self.check() else { finish(); return }
                    let v = await op()
                    if box.open { box.value = v; finish() }
                }
                if let limit { Task { @MainActor in
                    try? await Task.sleep(for:.milliseconds(limit))
                    if box.open { self.lose(.timeout) }
                } }
            }
            guard check() else { box.value = nil; return nil }
            return box.value
        }
        // Failure is a numeric code, or nil when the run was lost.
        func open() async -> (Opened?,String?) {
            var failure:String?
            let gate:Gate = { [weak self] stage in
                guard let self, self.lost == nil else { throw CancellationError() }
                if case .filter(let w) = stage, w.sorted() != self.env.windows.sorted() { self.lose(.excluded) }
                guard self.check() else { throw CancellationError() }
            }
            let o:Opened? = await call(limit:Limits.call) {
                self.opens += 1; self.needsClose = true
                do { return try await self.env.open(gate) } catch { failure = CaptureProbe.code(error); return nil }
            }
            return (o,failure)
        }
        func read() async -> Capture.Reading? { await call(limit:Limits.call) { await self.env.read() } }
        func rest(_ d:Duration) async { if d > .zero { let _:Bool? = await call(limit:nil) { await self.env.rest(d); return true } } }

        private func beginClose() {
            guard needsClose else { return }
            needsClose = false; closes += 1
            let n = closes
            closing = n
            env.stop { [weak self] stopped in
                guard let self, self.closing == n else { return }
                self.closing = nil
                if !stopped { self.stopConfirmed = false }
                let c = self.closed; self.closed = nil; c?()
            }
        }
        private func waitClosed() async -> Bool {
            guard let n = closing else { return stopConfirmed }
            await withCheckedContinuation { (c:CheckedContinuation<Void,Never>) in
                closed = { c.resume() }
                Task { @MainActor in
                    await self.env.closeLimit()
                    // The wait is over, so ending the run does not start another one.
                    if self.closing == n, let c = self.closed { self.closing = nil; self.closed = nil; self.stopConfirmed = false; c() }
                }
            }
            return stopConfirmed
        }
        // The normal end of one subscription. A stop that hangs or fails ends the run.
        func close() async {
            beginClose()
            if !(await waitClosed()) { lose(.timeout) }
        }
        func pairDone() { completed += 1 }
        func aborted(_ code:Code) -> Report {
            Report(line:"ABORT \(code.rawValue) streams-requested=\(opens) stops=\(closes) stop-confirmed=\(stopConfirmed ? 1 : 0) pairs-before=\(completed) not-evidence-about-pixels",exit:4,code:code)
        }
    }

    /// Print `line` once, last.
    package struct Report: Sendable { package let line:String, exit:Int32, code:Code? }

    /// SIGTERM, SIGINT and SIGHUP end the run like any other loss.
    @MainActor private static var sources = [DispatchSourceSignal]()
    @MainActor package static func signals(_ session:Session) {
        sources.forEach { $0.cancel() }
        sources = [SIGTERM,SIGINT,SIGHUP].map { n in
            signal(n,SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal:n,queue:.main)
            s.setEventHandler { MainActor.assumeIsolated { session.lose(.signal) } }
            s.resume()
            return s
        }
    }

    // A domain hash and a number. Never the text.
    package static func code(_ error:Error) -> String {
        let e = error as NSError
        return "\(String(hash(Data(e.domain.utf8)),radix:16)):\(e.code)"
    }
    static func hash(_ d:Data) -> UInt64 { d.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 } }
}
#endif
