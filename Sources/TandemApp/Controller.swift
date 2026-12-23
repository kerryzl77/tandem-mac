import AppKit
import TandemInput
import TandemCore
import TandemLive
import TandemSession

@MainActor final class Controller: NSObject {
    let credentials = AppCredentials()
    let bubble = Bubble()
    let shortcut = HotKey()
    private let clock: any SessionClock
    let decision: Decision
    static let logs = FileManager.default.urls(for:.libraryDirectory,in:.userDomainMask)[0]
        .appendingPathComponent("Logs/Tandem",isDirectory:true)
    private var state = SessionState()
    private var loop: Loop?
    private var ready = false
    private var queued: String?
    private var keys = PanelKeys()
    private var idle: Task<Void,Never>?
    private var voice = true
    private var physical = PhysicalInput()
    private var clickedApproval = false
    private(set) var pauseDeadline: ContinuousClock.Instant?
    var menuOpen = false
    private var recovery: Task<Void,Never>?
    #if DEBUG
    var reviewRequest: ((Loop) -> Request)?
    var denyForMeasurement = false
    var renderOffscreen = false
    #endif
    var needsSetup: () -> Void = {}
    var busy: Bool { state.active || state.paused }

    init(clock: any SessionClock = SystemSessionClock()) {
        self.clock = clock
        decision = Decision(clock:clock)
        super.init()
        shortcut.stop = { [weak self] in
            guard let self, busy else { return }
            stop(PanelKeys.periodStop,control:.globalShortcut)
        }
        bubble.cancel = { [weak self] reason in
            guard let self else { return }
            if state.active || state.paused {
                stop(reason,control:reason == PanelKeys.periodStop ? .panelShortcut : .button)
            } else { bubble.show(expanded:false) }
        }
        bubble.toggleMic = { [weak self] in
            guard let self, let loop, voice, busy, !decision.pending else { return }
            loop.setMicrophoneMuted(!loop.microphoneMuted)
            bubble.showMicrophone(muted:loop.microphoneMuted,confirming:false)
        }
        bubble.answer = { [weak self] yes in
            guard let self, decision.pending else { return }
            clickedApproval = yes
            decision.resolve(yes)
        }
        bubble.start = { [weak self] in self?.open(control:.bubble) }
        bubble.accepts = { [weak self] in
            guard let self else { return false }
            return decision.pending || !state.active || !ready || state.phase == .listening
        }
        bubble.send = { [weak self] text in self?.send(text) }
    }
    func update(_ event: SessionState.Event, _ text: String?, failure: Error? = nil) {
        let wasActive = busy
        if case .resume = event { idle?.cancel() }
        state.apply(event)
        if !state.paused { pauseDeadline = nil }
        let message: String?
        switch event {
        case .ready where text == "Stopped by request":
            message = "Stopped by request. The session is open for your next request."
        case .action: message = Bubble.taskTitle(text)
        case .fail: message = SessionNotice.failure(failure ?? Failure("Unknown"))
        case .stop: message = SessionNotice.stop(text ?? "")
        default: message = text
        }
        bubble.render(state.phase,message,confirming:state.active && state.phase == .waiting,active:busy,paused:state.paused,
                      microphoneMuted:voice && busy ? loop?.microphoneMuted : nil)
        #if DEBUG
        if renderOffscreen { return }
        #endif
        if busy != wasActive { shortcut.enableStop(busy) }
        bubble.show()
    }
    func open(_ initial: String? = nil, control: Loop.StartControl) {
        if state.paused {
            guard loop?.resume(control:control) == true else { return }
            recovery?.cancel()
            update(.resume,nil)
            armIdle()
            if let initial { send(initial) }
            else { bubble.show(focus:true) }
            return
        }
        if state.active {
            if state.phase == .waiting || state.phase == .listening { bubble.show(focus:true) }
            else { bubble.reveal() }
            return
        }
        guard loop == nil else { return }
        do {
            guard credentials.available else {
                if initial != nil { needsSetup(); return }
                bubble.showUnconfigured { [weak self] in self?.needsSetup() }
                return
            }
            let enabled = UserDefaults.standard.object(forKey:"voice") as? Bool ?? true
            try Loop.preflight(mic:enabled)
            guard let key = try credentials.current(), !key.isEmpty else { throw SessionIssue.credential }
            let log = try EventLog(url:Self.logs.appendingPathComponent(UUID().uuidString+".jsonl"),secret:key)
            let executor = try TandemInput.Executor()
            let session = Loop(executor:executor,log:log,startControl:control)
            session.settings.effort = ModelSettings.Effort(rawValue:UserDefaults.standard.string(forKey:"effort") ?? "") ?? .medium
            // Experiment, off unless set. Delete the default to roll back.
            session.settings.observeChange = UserDefaults.standard.bool(forKey:"observeChange")
            var request: Request = enabled ? .mic : .text("")
            #if DEBUG
            if let reviewRequest {
                guard enabled else { throw Failure("Enable Voice for recorded playback") }
                request = reviewRequest(session)
            }
            #endif
            attach(session,executor:executor,voice:enabled)
            queued = initial
            bubble.show(focus:initial == nil)
            Task {
                do {
                    let result = try await run(request,key:key,seconds:86400)
                    if busy { update(.stop,result == "REFUSED" ? "Declined. Nothing approved." : result) }
                } catch {
                    if busy {
                        log.write("local",["type":"failure","reason":log.safe(String(describing:error))])
                        update(.fail,nil,failure:error)
                    }
                }
                detach()
            }
        } catch {
            update(.fail,nil,failure:error)
            needsSetup()
        }
    }

    private func listen() {
        guard state.active else { return }
        update(.ready,nil)
        armIdle()
    }
    private func armIdle() {
        idle?.cancel()
        guard loop?.responseInFlight != true else { return }
        let start = clock.now
        idle = Task { [weak self,clock] in
            do {
                try await clock.sleep(until:start + .seconds(60))
                guard let self, !Task.isCancelled, state.phase == .listening || state.phase == .thinking else { return }
                loop?.standby(true)
                update(.ready,voice ? "On standby. Type to continue, or speak with the mic on." : "On standby. Type to continue.")
                try await clock.sleep(until:start + .seconds(300))
                if !Task.isCancelled, state.phase == .listening { stop("Idle session ended") }
            } catch {}
        }
    }
    private func thinking() {
        guard state.active else { return }
        idle?.cancel()
        loop?.standby(false)
        bubble.releaseFocus()
        update(.request,"Working on your request…")
    }
    private func send(_ text: String) {
        if decision.pending {
            if keys.holdForReturnRelease(text) { return }
            decision.respond(text)
            return
        }
        guard state.active else { open(text,control:.textField); return }
        guard ready, let loop else { queued = text; return }
        guard state.phase == .listening else { return }
        thinking()
        Task {
            do { try await loop.submit(text) }
            catch { if self.loop === loop && state.active { loop.stop("Couldn’t submit the request",failure:error) } }
        }
    }
    func attach(_ session: Loop, executor: TandemInput.Executor, voice: Bool) {
        loop = session
        self.voice = voice
        keys = PanelKeys()
        physical = PhysicalInput(now:clock.now)
        clickedApproval = false
        update(.open,"Connecting…")
        executor.panelInput = { [weak self, weak session] input in
            guard let self, let session, self.loop === session else { return false }
            return self.handle(input)
        }
        session.clearPointer = { [weak self] point in self?.bubble.clear(point) ?? false }
        let boundary = session.beforeEvent
        session.beforeEvent = { [weak self] event in
            if let x = event.x, let y = event.y,
               self?.bubble.controlInput(.init(kind:.mouseDown,time:0,x:x,y:y)) == true {
                throw SessionIssue.controls
            }
            try boundary?(event)
        }
        session.describeConfirmation = true
        session.speakerEnabled = voice
        session.onReady = { [weak self] in
            guard let self, state.active else { return }
            ready = true
            listen()
            if let queued { self.queued = nil; send(queued) }
        }
        session.onResumeSpeech = { [weak self] in
            self?.recovery?.cancel()
            self?.update(.resume,nil)
        }
        session.onSpeechStandby = { [weak self] in
            guard let self, state.active else { return }
            update(.ready,"You spoke, so I paused. Speak or type to continue.")
            armIdle()
        }
        session.onSpeech = { [weak self] in
            self?.thinking()
            // A transcript may have no delegated response. Keep normal idle limits.
            self?.armIdle()
        }
        session.onResponseActivity = { [weak self] active in
            guard let self, state.active else { return }
            if active {
                idle?.cancel()
                if loop?.onStandby == true { thinking() }
            } else if state.phase == .thinking || state.phase == .listening { armIdle() }
        }
        session.onAct = { [weak self] in
            guard let self, state.active else { return }
            idle?.cancel()
            loop?.standby(false)
            bubble.releaseFocus()
            let title = loop?.currentRequest ?? ""
            update(.action,title.isEmpty ? "Working on your Mac…" : String(title.prefix(120)))
        }
        session.onVoiceReply = { [weak self] answer in
            guard let self, state.active, state.phase == .thinking || state.phase == .listening else { return }
            update(.ready,answer)
            armIdle()
        }
        session.onAnswer = { [weak self] answer in
            guard let self, state.active else { return }
            update(.ready,answer)
            armIdle()
        }
        session.onApprovedBatchEnd = { [weak self] in self?.clickedApproval = false }
        session.onRequestStop = { [weak self] in
            guard let self else { return }
            recovery?.cancel()
            queued = nil
            clickedApproval = false
            decision.resolve(false)
            keys.endDecision()
            if state.paused { update(.resume,nil) }
        }
        session.onPause = { [weak self] task in
            guard let self, state.active else { return }
            let mayRecheck = (state.phase == .acting || state.phase == .thinking || loop?.speechPending == true)
                && !decision.pending && !task.isEmpty
            clickedApproval = false
            decision.resolve(false)
            keys.endDecision()
            queued = nil
            let summary = task.isEmpty ? "" : String(task.prefix(86)) + "\n"
            update(.pause,summary + (mayRecheck ? "You have control. Screen sharing continues. Stop ends the session." :
                "Actions paused. Screen sharing continues. Give a follow-up to continue."))
            recovery?.cancel()
            if mayRecheck { scheduleRecheck() }
            idle?.cancel()
            let deadline = clock.now.advanced(by:.seconds(300))
            pauseDeadline = deadline
            idle = Task { [weak self,clock] in
                do { try await clock.sleep(until:deadline) } catch { return }
                guard let self, !Task.isCancelled, state.paused, pauseDeadline == deadline else { return }
                stop("Paused session ended after five minutes")
            }
        }
        session.onStop = { [weak self, weak session] reason in
            guard let self else { return }
            decision.resolve(false)
            if let failure = session?.stopFailure {
                update(.fail,nil,failure:failure)
            } else { update(.stop,reason) }
        }
    }
    private func scheduleRecheck() {
        recovery = Task { [weak self, weak loop, clock] in
            while !Task.isCancelled {
                guard let until = self?.physical.quietUntil else { return }
                do { try await clock.sleep(until:until) } catch { return }
                guard !Task.isCancelled, let self, let loop, self.loop === loop, state.paused else { return }
                guard clock.now >= physical.quietUntil else { continue }
                guard physical.released, !bubble.editing, !menuOpen else {
                    do { try await clock.sleep(until:clock.now + .milliseconds(100)) } catch { return }
                    continue
                }
                guard loop.resume(control:.quiet) else { return }
                idle?.cancel()
                update(.resume,nil)
                update(.action,"Rechecking · " + loop.currentRequest)
                do { try await loop.reassess() }
                catch {
                    if self.loop === loop && state.active {
                        loop.stop("Couldn’t check the desktop",failure:SessionNotice.recheckFailure(error))
                    }
                }
                return
            }
        }
    }

    func run(_ request: Request, key: String, seconds: Int) async throws -> String {
        guard let loop, state.active else { throw CancellationError() }
        return try await loop.start(request,key:key,seconds:seconds,denyRisky:false) { [weak self] label in
            await self?.confirm(label) ?? false
        }
    }
    func detach() {
        if busy { update(.stop,"Stopped") }
        recovery?.cancel()
        idle?.cancel()
        decision.resolve(false)
        loop = nil
        queued = nil
        ready = false
    }
    func stop(_ reason: String = "Stopped", control: Loop.StopControl? = nil) {
        decision.resolve(false)
        if busy { loop?.stop(reason,control:control) }
        else { update(.stop,reason) }
    }
    func confirm(_ label: String) async -> Bool {
        #if DEBUG
        if denyForMeasurement { return false }
        #endif
        guard state.active else { return false }
        update(.confirm,label + "\nClick or type Yes or No within 60 seconds.")
        let yes = await decision.ask()
        keys.endDecision()
        bubble.releaseFocus()
        guard state.active else { return false }
        if yes { update(.yes,"Approved. Checking the target…") }
        // A refusal stays visibly in review until the connection closes.
        return yes
    }
    func handle(_ e: ObservedInput) -> Bool {
        guard !e.isOurs else { return true }
        if let reason = keys.stopReason(e) { stop(reason,control:.inputTap); return true }
        physical.observe(e,now:clock.now)
        // Until the startup frame and input monitors are ready there is
        // no work to revoke. Local emergency shortcuts were handled above.
        if !ready || state.paused { return true }
        if clickedApproval && e.kind == .mouseMove { return true }
        if keys.mustYield(e, phase:state.phase) { return false }
        if decision.pending, keys.decisionReturn(e, inPanel:bubble.controlInput(e)) {
            decision.respond("yes")
            return true
        }
        if e.kind == .keyDown && !e.repeated {
            if e.keyCode == Keys.escapeKeyCode, decision.pending { decision.resolve(false); return true }
            if state.phase == .listening || decision.pending {
                let shortcut = Shortcut(rawValue:UserDefaults.standard.integer(forKey:"shortcut")) ?? .control
                if shortcut.matches(e) { return true }
            }
        }
        if e.kind == .flagsChanged || e.kind == .keyUp { return true }
        if (e.kind == .mouseDown || e.kind == .mouseUp), bubble.controlInput(e) { return true }
        if decision.pending || state.phase == .listening {
            if e.kind == .mouseMove || bubble.controlInput(e) { return true }
        }
        return false
    }
}

struct PanelKeys {
    static let periodStop = "Stopped by ⌘⇧."
    private var kill = KillSwitch()
    private var returnDown = false
    private var typedYes = false

    mutating func stopReason(_ e: ObservedInput) -> String? {
        guard !e.isOurs, e.kind == .keyDown, !e.repeated else { return nil }
        if e.keyCode == Keys.escapeKeyCode, kill.onEscape(at:e.time) { return "Stopped by double Escape" }
        let flags = Keys.flags(for:["cmd","shift"])
        if e.keyCode == Keys.codes["."] && e.flags & flags == flags { return Self.periodStop }
        return nil
    }

    func mustYield(_ e: ObservedInput, phase: Phase) -> Bool {
        phase == .acting && !e.isOurs && [.flagsChanged,.keyDown,.keyUp].contains(e.kind)
    }

    // A typed Yes is complete after the submit key comes up. Stay in
    // Waiting until then so its release cannot interrupt the approved batch.
    mutating func decisionReturn(_ e: ObservedInput, inPanel: Bool) -> Bool {
        guard e.keyCode == Keys.codes["return"], !e.isOurs else { return false }
        if e.kind == .keyDown && inPanel { returnDown = true }
        if e.kind == .keyUp {
            defer { endDecision() }
            return returnDown && typedYes
        }
        return false
    }

    mutating func holdForReturnRelease(_ text: String) -> Bool {
        typedYes = returnDown && text.lowercased() == "yes"
        return typedYes
    }

    mutating func endDecision() { returnDown = false; typedYes = false }
}

struct PhysicalInput {
    private var held = Set<UInt16>()
    private var pointerDown = false
    private(set) var quietUntil: ContinuousClock.Instant
    init(now: ContinuousClock.Instant = .now) { quietUntil = now }
    private var modifiers: UInt64 = 0

    mutating func observe(_ e: ObservedInput, now: ContinuousClock.Instant = .now) {
        guard !e.isOurs else { return }
        // A key can go down and up between two polls. Leave room for the
        // next character even when all keys are momentarily up.
        let typing = [.keyDown,.keyUp,.flagsChanged].contains(e.kind)
        let deadline = now.advanced(by:.milliseconds(typing ? 400 : 100))
        quietUntil = max(quietUntil, deadline)
        modifiers = e.flags & Keys.flags(for:["cmd","shift","control","option","fn"])
        switch e.kind {
        case .keyDown: if let key = e.keyCode { held.insert(key) }
        case .keyUp: if let key = e.keyCode { held.remove(key) }
        case .mouseDown, .mouseDrag: pointerDown = true
        case .mouseUp: pointerDown = false
        default: break
        }
    }

    var released: Bool {
        held.isEmpty && modifiers == 0 && !pointerDown
    }
}
