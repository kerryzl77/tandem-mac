import AppKit
import AVFoundation
import TandemCapture
import TandemLive
import TandemCore
import TandemInput

public enum Request {
    case text(String), wav([Int16]), mic
}

/// Optional limits for measurements on a real desktop. They may only
/// narrow the available screen area and veto commands.
@MainActor public protocol Boundary {
    var context: String { get }
    var region: CGRect { get }
    func check(_ act: Act) throws
    func validate(_ event: OSEvent) throws
    func observed(_ act: Act, _ result: BatchResult) async throws
}

// Confirmation temporarily silences both directions. Only the user can
// lift a manual microphone mute, including after a declined action.
struct SessionAudio {
    var muted = false
    var confirming = false
    var input: Bool { !muted && !confirming }
    var output: Bool { !confirming }
}

@MainActor public final class Loop {
    // Identify a control without retaining any key events or pointer coordinates.
    public enum StartControl: String { case bubble, menu, shortcut, textField, voice, quiet }
    public enum StopControl: String { case button, menu, panelShortcut, globalShortcut, inputTap, voice, settings, quit, refusal }
    private let startControl: StartControl?
    private weak var connection: Session?
    private var audio = SessionAudio() {
        didSet {
            connection?.setAudio(input:audio.input,output:audio.output)
            guard !audio.input, brain?.cancelRecovery(audio.muted ? "mute" : "confirmation") == true else { return }
            if !audio.confirming { onSpeechStandby?() }
        }
    }
    public var microphoneMuted: Bool { audio.muted }
    public func setMicrophoneMuted(_ muted: Bool) {
        guard stopped == nil, !audio.confirming, muted != audio.muted else { return }
        audio.muted = muted
        log.write("local", ["type":"microphone", "muted":muted])
    }
    #if DEBUG
    public var recordedStop: [Int16]?
    func sendRecording(after characters: Int, enqueue: ([Int16]) -> Void) {
        guard let pcm = recordedStop, characters >= 47, audio.input else { return }
        recordedStop = nil
        enqueue(pcm)
        log.write("local", ["type":"recorded_stop", "posted_characters":characters])
    }
    #endif
    public var onScreenshot: ((String, Data) throws -> Void)?
    public var beforeAct: ((Act) throws -> Void)?
    public var beforeEvent: ((OSEvent) throws -> Void)?
    public var settings = ModelSettings()
    public var speakerEnabled = false
    package private(set) var onStandby = false
    package private(set) var responseInFlight = false
    package var onResponseActivity: ((Bool) -> Void)?
    public func standby(_ enabled: Bool) { onStandby = enabled }
    public var onReady: (() -> Void)?
    public var onAnswer: ((String) -> Void)?
    public var onVoiceReply: ((String) -> Void)?
    public var onSpeechStandby: (() -> Void)?
    public var onSpeech: (() -> Void)?
    public var onAct: (() -> Void)?
    public var onStop: ((String) -> Void)?
    public var onApprovedBatchEnd: (() -> Void)?
    public var onRequestStop: (() -> Void)?
    public var onPause: ((String) -> Void)?
    public private(set) var paused = false
    public var currentRequest: String { brain?.currentRequest ?? "" }
    package var speechPending: Bool { brain?.speechPending == true }
    public var onResumeSpeech: (() -> Void)?
    private var invalidateFrames: (() -> Void)?
    private var releasedAt: UInt64?

    // Renew the ticket for a fresh observation, never for the old batch.
    public func resume(control: StartControl) -> Bool {
        guard paused, stopped == nil, executor.stopReason == nil, let brain else { return false }
        ticket = executor.generation
        releasedAt = executor.lastInputTime
        brain.resume()
        onStandby = false
        paused = false
        log.write("local",["type":"resume","control":control.rawValue])
        return true
    }
    public func reassess() async throws {
        guard let brain, stopped == nil else { return }
        let arrival = ticket
        do { try await brain.reassess() }
        catch where stopped == nil && (paused || arrival != ticket) { return }
    }
    public var clearPointer: ((CGPoint) -> Bool)?
    public var describeConfirmation = false
    public private(set) var renderedBuffers = 0

    public func submit(_ request: String) async throws {
        guard let brain, stopped == nil else { throw SessionIssue.unavailable }
        try checkInput()
        log.write("local", ["type":"request","text":request])
        let arrival = ticket
        do { try await brain.submit(request) }
        catch where stopped == nil && (paused || arrival != ticket) { return }
    }

    private let executor: TandemInput.Executor
    private let log: any SessionLog
    let capture = Capture()

    func refreshAfterTakeover() async throws {
        guard let release = releasedAt else { return }
        let arrival = ticket
        try await capture.refresh(after:release)
        try checkInput()
        guard arrival == ticket else { throw InputFailure.interrupted }
        releasedAt = nil
    }
    // Read only. Input, Stop and new speech or text end it by an error. Muting
    // does not end a task, so it only ends the watch.
    func observe(_ milliseconds: Int, prior: String?, clock: any SessionClock = SystemSessionClock(),
                 sample: (() throws -> [UInt32])? = nil) async throws -> ScreenChange {
        try checkInput()
        let start = clock.now, arrival = ticket, muted = audio.muted, region = boundary?.region
        let image = shown.flatMap {
            $0.id == prior && $0.ticket == ticket && $0.input == executor.lastInputTime && $0.region == region ? $0.pixels : nil
        }
        func proceed() throws -> Bool {
            try checkInput()
            guard arrival == ticket else { throw InputFailure.interrupted }
            return muted || !audio.muted
        }
        guard let sample else {
            try await refreshAfterTakeover()
            return try await capture.watch(milliseconds,region:region,prior:image,since:start,clock:clock,proceed:proceed)
        }
        return try await Capture.watch(milliseconds,prior:image,since:start,clock:clock,proceed:proceed,sample:sample)
    }
    // The last settled screenshot. Any input, Stop, speech interruption or
    // change of region since then makes it unusable as a baseline.
    private var shown: (id: String, pixels: [UInt32], region: CGRect?, ticket: UInt64, input: UInt64?)?
    func remember(_ id: String, _ pixels: [UInt32]?) {
        shown = pixels.map { (id,$0,boundary?.region,ticket,executor.lastInputTime) }
    }
    func enableObservation(_ live: LiveBrain) {
        guard settings.observeChange else { return }
        live.observe = { [unowned self] in try await observe($0,prior:$1) }
    }
    var configuration: Object { Prompt.config(context: boundary?.context ?? "", settings: settings) }
    private var brain: LiveBrain?
    private let boundary: (any Boundary)?
    private var stopped: String?
    private var ticket: UInt64 = 0

    public init(executor: TandemInput.Executor, log: any SessionLog, boundary: (any Boundary)? = nil,
                startControl: StartControl? = nil) {
        self.startControl = startControl
        self.executor = executor
        self.log = log
        self.boundary = boundary
    }

    public static func preflight(mic: Bool) throws {
        try TandemInput.Executor.preflight()
        guard CGPreflightScreenCaptureAccess() else { throw SessionIssue.screenPermission }
        if mic, AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            throw SessionIssue.microphonePermission
        }
    }

    func logStart(seconds: Int, denyRisky: Bool) {
        var event: Object = ["type": "start", "max_seconds": seconds, "deny_risky": denyRisky]
        event["control"] = startControl?.rawValue
        log.write("local", event)
    }

    public private(set) var stopFailure: Error?
    public func stop(_ reason: String = "Stopped", control: StopControl? = nil, failure: Error? = nil) {
        guard stopped == nil else { return }
        stopFailure = failure
        stopped = reason
        paused = false
        executor.stop(reason)
        onStop?(reason)
        brain?.close()
        var event: Object = ["type": "stop", "reason": reason, "posts": executor.postedCount]
        event["control"] = control?.rawValue
        log.write("local", event)
    }

    // Keep the CLI's terminal interrupt. Only an interactive, ready session
    // can resume. The tap has already released held inputs and revoked tickets.
    func enableTakeover(_ live: LiveBrain, bridge: ToolBridge) {
        brain = live
        invalidateFrames = { bridge.requireNewFrame() }
        live.onApprovedBatchEnd = { [weak self] in self?.onApprovedBatchEnd?() }
        live.postingCounts = { [weak self] in (self?.executor.postedCharacters ?? 0,self?.executor.postedCount ?? 0) }
        live.interruptedText = { [weak self] in self?.executor.interruptedText ?? "" }
        live.onResponseActivity = { [weak self] active in
            guard let self, stopped == nil, responseInFlight != active else { return }
            responseInFlight = active
            onResponseActivity?(active)
        }
        live.onSpeechInterruption = { [weak self] in
            guard let self, stopped == nil, audio.input else { return false }
            revokeWork()
            onSpeechStandby?()
            log.write("local",["type":"speech_interruption","posts":executor.postedCount,"held":executor.heldCount])
            return true
        }
        live.onRequestStop = { [weak self] in
            guard let self, stopped == nil else { return }
            revokeWork()
            paused = false
            audio.confirming = false
            onRequestStop?()
            log.write("local", ["type":"request_stopped", "posts":executor.postedCount,
                                "held":executor.heldCount])
        }
    }

    private func revokeWork() {
        executor.cancelBatch()
        releasedAt = mach_absolute_time()
        ticket = executor.generation
        invalidateFrames?()
    }

    func checkInput() throws {
        if let reason = executor.stopReason {
            stop(reason,control:.inputTap)
            throw InputFailure.interrupted
        }
        guard !paused else { throw InputFailure.interrupted }
        if executor.generation != ticket {
            if let onPause, let brain, let invalidateFrames, stopped == nil {
                paused = true
                audio.confirming = false
                invalidateFrames()
                log.write("local",["type":"pause","control":"inputTap","posts":executor.postedCount,
                                   "held":executor.heldCount])
                do { onPause(try brain.pause()) }
                catch { stop("Couldn’t pause the connection") }
            } else { stop("Interrupted by user input",control:.inputTap) }
            throw InputFailure.interrupted
        }
        try executor.check(ticket)
    }

    private func monitor(_ session: Session, deadline: ContinuousClock.Instant) async {
        var next = ContinuousClock.now
        while !Task.isCancelled && stopped == nil {
            if ContinuousClock.now >= deadline { stop("Timeout"); return }
            do {
                if !paused || executor.stopReason != nil { try checkInput() }
                else { try executor.check(executor.generation) }
                if !onStandby, ContinuousClock.now >= next {
                    session.video(try capture.buffer(region: boundary?.region))
                    next = .now + .milliseconds(200)
                }
                try await Task.sleep(for: .milliseconds(10))
            } catch {
                if paused && error as? InputFailure == .interrupted && executor.stopReason == nil { continue }
                if !Task.isCancelled { stop(log.safe(String(describing: error)), failure:error) }
                return
            }
        }
    }

    public func start(_ request: Request, key: String, seconds: Int, denyRisky: Bool,
                      confirm: @escaping (String) async -> Bool) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(seconds)
        let device: WaveDevice?
        if case .mic = request { device = nil } else { device = WaveDevice() }
        try Self.preflight(mic: device == nil)
        ticket = executor.generation
        logStart(seconds:seconds,denyRisky:denyRisky)
        if case .text(let text) = request, denyRisky && LiveBrain.risky(text) {
            log.write("local", ["type": "request", "text": text])
            log.write("local", ["type": "needs_confirmation", "allowed": false])
            stop("REFUSED")
            return "REFUSED"
        }
        guard !key.isEmpty else { throw SessionIssue.credential }
        if speakerEnabled { try device?.enableOutput() }
        try await capture.start()
        do {
            let result = try await run(request, device: device, key: key, deadline: deadline,
                                       denyRisky: denyRisky, confirm: confirm)
            renderedBuffers = device?.renderedBuffers ?? 0
            if let device, speakerEnabled {
                log.write("local", ["type":"audio_playout", "audible_buffers":device.renderedBuffers])
            }
            try await capture.stop()
            return result
        } catch {
            try? await capture.stop()
            throw error
        }
    }

    private func run(_ request: Request, device: WaveDevice?, key: String, deadline: ContinuousClock.Instant,
                     denyRisky: Bool, confirm: @escaping (String) async -> Bool) async throws -> String {
        try checkInput()
        let session = try Session(model: .live, wave: device, log: log, config: configuration)
        connection = session
        if audio.muted { session.setAudio(input:false,output:true) }
        let bridge = ToolBridge(executor: executor, validate: { [weak self, boundary, beforeEvent] event in
            try beforeEvent?(event)
            try boundary?.validate(event)
            #if DEBUG
            if let self, let device, recordedStop != nil {
                sendRecording(after:executor.postedCharacters,enqueue:device.enqueue)
            }
            #endif
        })
        bridge.clearPointer = clearPointer
        let live = LiveBrain(transport: session, log: log, settle: { [unowned self] in
            let arrival = ticket
            let stable = try await capture.settle(region: boundary?.region)
            try checkInput()
            guard arrival == ticket else { throw InputFailure.interrupted }
            try await refreshAfterTakeover()
            return stable
        }, capture: { [unowned self] in
            let (record, jpeg, hash) = try capture.shot(bridge: bridge, region: boundary?.region)
            remember(record.id, capture.reference)
            try onScreenshot?(record.id, jpeg)
            let m = record.mapping
            return (Frame(id: record.id, bounds: CGRect(x: m.display.x, y: m.display.y,
                    width: m.display.widthPt, height: m.display.heightPt), width: m.shotW, height: m.shotH), jpeg, hash)
        }, execute: { [unowned self] act, approved in
            try checkInput()
            try Self.preflight(mic: device == nil)
            try beforeAct?(act)
            do { try boundary?.check(act) }
            catch { return BatchResult(Array(repeating: .invalid, count: act.commands.count), note: String(describing: error)) }
            let result = await bridge.run(act, ticket: ticket, confirmed: approved)
            self.log.write("local", ["type": "execution", "frame_id": act.frame_id,
                                     "statuses": result.results.map(\.status)])
            try checkInput()
            if !result.results.contains(.confirm) && !result.results.contains(.interrupted) {
                if boundary != nil { try await Task.sleep(for: .milliseconds(450)) }
                try checkInput()
                try await boundary?.observed(act, result)
            }
            return result
        }, confirm: { [unowned self] pending in
            guard !denyRisky, (try? checkInput()) != nil else { return false }
            let arrival = ticket
            executor.awaitingDecision = true
            audio.confirming = true
            defer { executor.awaitingDecision = false }
            let approved: Bool
            if describeConfirmation, let act = try? JSONDecoder().decode(Act.self, from: Data(pending.utf8)) {
                approved = await bridge.approve(act) { label in
                    guard arrival == self.ticket, (try? self.checkInput()) != nil else { return false }
                    return await confirm(label)
                }
            } else {
                approved = await confirm(pending)
            }
            // Refusal ends the session. Never reopen the mic during teardown.
            guard approved, stopped == nil, arrival == ticket, (try? checkInput()) != nil else { return false }
            audio.confirming = false
            return true
        })
        enableObservation(live)
        live.initialFrameReady = onReady != nil
        live.onAct = onAct
        live.onSpeech = onSpeech
        live.onResumeSpeech = { [weak self] in
            guard let self, audio.input, resume(control:.voice) else { return false }
            onResumeSpeech?()
            return true
        }
        live.onVoiceReply = onVoiceReply
        if let onAnswer {
            live.onAnswer = { [weak self] answer in
                self?.log.write("local", ["type":"answer","text":answer])
                onAnswer(answer)
            }
        }
        brain = live
        let monitor = Task { await self.monitor(session, deadline: deadline) }
        defer {
            monitor.cancel()
            live.close()
            invalidateFrames = nil
            brain = nil
            connection = nil
            log.write("local", ["type": "end", "acts": live.acts, "posts": executor.postedCount,
                                "held": executor.heldCount])
        }
        do {
            try await live.connect(key: key)
            let answer = try await live.run {
                try self.checkInput()
                switch request {
                case .text(let text):
                    self.log.write("local", ["type": "request", "text": text])
                    if !text.isEmpty { try live.text(text) }
                case .wav(let pcm):
                    try await Task.sleep(for: .milliseconds(350))
                    self.log.write("local", ["type": "request", "source": "wav", "samples": pcm.count])
                    device?.enqueue(pcm)
                case .mic:
                    self.log.write("local", ["type": "request", "source": "mic"])
                }
                self.enableTakeover(live,bridge:bridge)
                self.onReady?()
            }
            log.write("local", ["type": "answer", "text": answer])
            if answer == "REFUSED" {
                stop("Declined. Nothing approved.",control:.refusal)
                return answer
            }
            // Allow Live to voice the backend result. No more tools run.
            if case .text = request {} else if stopped == nil && answer != "REFUSED" {
                try await Task.sleep(for: .seconds(3))
            }
            return stopped ?? answer
        } catch {
            if let stopped { return stopped }
            throw error
        }
    }
}
