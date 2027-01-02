import AppKit
import AVFoundation
import TandemInput
import TandemCore
import TandemLive
import TandemSession
import TandemMemory

@MainActor protocol CountdownPanel: AnyObject {
    func beginCountdown(_ label: String, seconds: Int, at point: CGPoint?)
    @discardableResult func countdown(_ seconds: Int) -> Bool   // The answer is not read. A card never cancels itself.
    func endCountdown()
}

extension Bubble: CountdownPanel {}

@MainActor final class Controller: NSObject {
    var credentials = AppCredentials()
    let bubble = Bubble()
    let shortcut = HotKey()
    private let clock: any SessionClock
    let decision: Decision
    static let logs = FileManager.default.urls(for:.libraryDirectory,in:.userDomainMask)[0]
        .appendingPathComponent("Logs/Tandem",isDirectory:true)
    private var state = SessionState()
    private var loop: Loop?
    var hasSession: Bool { loop != nil }
    private weak var reviewExecutor: TandemInput.Executor?
    private var ready = false
    private var queuedWindow: AXUIElement?
    private var queued: String?   // Typed words no connection has taken yet.
    // Requests handed to the session that the service does not have yet, oldest first.
    // A held one was overtaken and goes out in the note with the next turn.
    private struct Submission { let id: Int, text: String; var held = false }
    private var waiting = [Submission]()
    private var submissions = 0
    private static func adding(_ text: String, to earlier: String?) -> String { earlier.map { $0 + "\n" + text } ?? text }
    private var keys = PanelKeys()
    private var idle: Task<Void,Never>?
    private var voice = true
    private var physical = PhysicalInput()
    // The pointer may move and a key may come up while a card is open. The same input stays harmless
    // until the approved press has run.
    private var approvedByCard = false, clickedApproval = false
    private var reviewing = false       // From the open card until its answer is known here.
    private var cardPress = false       // The mouse went down on Tandem's controls while a card was open.
    private(set) var pauseDeadline: ContinuousClock.Instant?
    var menuOpen = false
    private var recovery: Task<Void,Never>?
    #if DEBUG
    var reviewRequest: ((Loop) -> Request)?
    var constrainReview: ((Loop) -> Void)?
    var denyForMeasurement = false
    var rehearsal: Rehearsal?
    // Before the session can capture or post. A list that no longer matches ends the start here.
    func confineRehearsal(_ session: Loop) throws {
        guard let rehearsal else { return }
        try rehearsal.confinement.verify()
        session.confine(rehearsal.confinement)
        session.meter = rehearsal.meter
    }
    var offscreenCountdown: (any CountdownPanel)?
    var renderOffscreen = false { didSet { bubble.renderOffscreen = renderOffscreen } }
    #endif
    var needsSetup: () -> Void = {}
    // Time limits the app applies by itself. None by default: a session stays
    // available through silence and a pause until Stop. A harness or a test
    // may set them.
    struct Limits {
        var standby: Duration?      // Quiet time before screen frames stop.
        var idleEnd: Duration?      // Quiet time before the session ends.
        var pauseEnd: Duration?     // Time paused by the user's hands before the session ends.
        var outerSeconds: Int?      // Longest session.
        static let none = Limits()
        static let timed = Limits(standby:.seconds(60),idleEnd:.seconds(300),pauseEnd:.seconds(300),outerSeconds:86400)
    }
    var limits = Limits.none
    var busy: Bool { state.active || state.paused }
    // Memory is on unless the user turned it off. That choice is kept.
    static func memoryOn(_ defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey:"memory") as? Bool ?? true }
    // The goal shown in the composer while work is open, with a count when there are several.
    var taskTitle: String? {
        guard let loop, let goal = loop.title else { return nil }
        let more = loop.openTasks - 1
        return Bubble.taskTitle(loop.watchCondition.map { "Watching · " + $0 } ?? goal,more:more)
    }
    // Set by the Stop button. A session started by typing then has no microphone.
    // Starting from the bubble, the menu or the shortcut brings voice back.
    private(set) var typedOnly = false
    var nextSessionUsesMicrophone: Bool {
        #if DEBUG
        if let rehearsal { return rehearsal.voice && !typedOnly }      // The list decides, whatever is saved.
        #endif
        return (UserDefaults.standard.object(forKey:"voice") as? Bool ?? true) && !typedOnly
    }
    // A Mac mini has no built-in microphone, and the permission can be on without one.
    var microphoneAllowed: () -> Bool = { Permission.mic.allowed }
    var hasMicrophone: () -> Bool = { AVCaptureDevice.default(for:.audio) != nil }
    // Starting by voice needs a microphone. A typed request goes ahead as text only.
    func startsWithMicrophone(_ control: Loop.StartControl) throws -> Bool {
        guard nextSessionUsesMicrophone else { return false }
        if hasMicrophone() {
            if microphoneAllowed() { return true }
            guard control == .textField else { throw SessionIssue.microphonePermission }
            return false
        }
        guard control == .textField else { throw SessionIssue.microphoneMissing }
        return false
    }
    // Words typed while the stopped session is still closing. They start the next one.
    var pendingStart: String?
    // The saved-memory folder. TANDEM_MEMORY_DIR points a fixture run at a throwaway folder.
    static var memoryFolder: URL {
        if let path = ProcessInfo.processInfo.environment["TANDEM_MEMORY_DIR"], !path.isEmpty { return URL(fileURLWithPath:path) }
        return ownerMemory
    }
    static var ownerMemory: URL {
        FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("Tandem/Memory")
    }
    // Nil until the running app loads it at launch. A Controller built in a test never opens the real file.
    private(set) var memory: MemoryStore?
    func loadMemory(folder: URL = Controller.memoryFolder, enabled: Bool = Controller.memoryOn()) {
        #if DEBUG
        // Whoever asks, a rehearsal opens only the empty folder beside its list.
        let (folder,enabled) = rehearsal.map { ($0.memory,true) } ?? (folder,enabled)
        #endif
        memory = try? MemoryStore(directory:folder,enabled:enabled)
        memory?.closeAbandoned()
    }
    // What the menu shows for "what do you remember". Reads the file again first, so hand edits count.
    func memorySummary() -> String {
        guard let memory else { return "Memory could not be opened on this Mac." }
        guard memory.enabled else { return MemoryStore.offText }
        let report = try? memory.reload()
        var text = memory.readable()
        if let aside = report?.setAside {
            text = "The saved file could not be read and was set aside as \(aside.lastPathComponent). Memory starts empty.\n\n" + text
        } else if let dropped = report?.dropped, dropped > 0 {
            text = "\(dropped) edited entr\(dropped == 1 ? "y was" : "ies were") left out because they held a secret, were too long or were malformed.\n\n" + text
        }
        return text
    }
    // Nil on success. Otherwise the reason, and nothing is reported erased.
    func eraseMemory() -> String? {
        guard let memory else { return "Memory could not be opened on this Mac." }
        do { try memory.forgetAll(); return nil }
        catch { return "Nothing was erased. " + error.localizedDescription }
    }
    func setMemory(_ on: Bool) -> String? {
        guard let memory else { return "Memory could not be opened on this Mac." }
        do { try memory.setEnabled(on); return nil }
        catch { return "Memory could not be turned \(on ? "on" : "off"). " + error.localizedDescription }
    }

    var quiet: QuietTiming
    // `workspace` tells when the Mac goes to sleep and when it is awake again.
    init(clock: any SessionClock = SystemSessionClock(), quiet: QuietTiming = .saved(),
         workspace: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.quiet = quiet
        self.clock = clock
        decision = Decision(clock:clock)
        super.init()
        workspace.addObserver(self,selector:#selector(systemWillSleep),name:NSWorkspace.willSleepNotification,object:nil)
        workspace.addObserver(self,selector:#selector(systemDidWake),name:NSWorkspace.didWakeNotification,object:nil)
        shortcut.stop = { [weak self] in
            guard let self, busy else { return }
            stop(PanelKeys.periodStop,control:.globalShortcut)
        }
        bubble.cancel = { [weak self] reason in
            guard let self else { return }
            if state.active || state.paused {
                // Stop ends the work and the voice session together. The composer
                // stays open and idle, and the next typed request starts without the microphone.
                // On an open card it declines that card and changes nothing else.
                if reason != PanelKeys.periodStop, !decision.pending { typedOnly = true }
                stop(reason,control:reason == PanelKeys.periodStop ? .panelShortcut : .button)
            } else { bubble.show(expanded:false) }
        }
        bubble.toggleMic = { [weak self] in
            guard let self, let loop, voice, busy, !decision.pending else { return }
            let interrupted = loop.speechPending
            loop.setMicrophoneMuted(!loop.microphoneMuted)
            if interrupted && loop.microphoneMuted { update(.ready,"Mic muted. Type to continue.") }
            bubble.showMicrophone(muted:loop.microphoneMuted,confirming:false)
        }
        bubble.answer = { [weak self] yes in
            guard let self, decision.pending else { return }
            decision.resolve(yes,source:.button)
            clickedApproval = yes && decision.source == .button
        }
        bubble.card = { [weak self] in self?.decision.generation ?? 0 }
        bubble.typed = { [weak self] in
            guard let self else { return }
            lettersUntil = clock.now + physical.quiet.keys
            _ = correcting()
        }
        bubble.writing = { [weak self] in self?.writing == true }
        bubble.start = { [weak self] in self?.open(control:.bubble) }
        // The idle mic button always brings voice back.
        bubble.startVoice = { [weak self] in
            guard let self else { return }
            typedOnly = false
            open(control:.bubble)
        }
        // × has already hidden the composer. Like the square it ends work, voice and capture.
        bubble.close = { [weak self] in
            guard let self, state.active || state.paused else { return }
            typedOnly = true
            decision.resolve(false)
            stop("Stopped",control:.button)
        }
        bubble.accepts = { [weak self] in
            guard let self else { return false }
            // Return clears the field only when a connection can accept the draft.
            if openingKey != nil { return false }
            if loop?.reconnecting == true {
                update(.note,"Reconnecting… Your draft is here. Press Return again once connected.")
                return false
            }
            return true
        }
        bubble.send = { [weak self] text in self?.send(text) }
    }
    func update(_ event: SessionState.Event, _ text: String?, failure: Error? = nil) {
        let wasActive = busy
        if case .resume = event { idle?.cancel() }
        // Drawing an ended session clears the field. Unless the user stopped it, put back what they
        // typed last, or else the words that never left. An answer to an approval is neither.
        // This happens before another session can open.
        var unsent = "", displaced: String?
        if event == .fail || event == .stop {
            var words = waiting.map(\.text)
            if event == .fail, let queued { words.append(queued) }
            if event == .fail || !words.isEmpty && loop?.stopControl == nil {
                let draft = bubble.unsentRequest
                let earlier = words.joined(separator:"\n")
                unsent = draft.isEmpty ? earlier : draft
                displaced = draft.isEmpty || words.isEmpty ? nil : earlier
            }
            waiting = []
            queued = nil
        }
        if event == .stop || event == .fail { bubble.scratchpad(.clear) }
        if event == .request || event == .confirm || event == .open || event == .note && text != nil {
            bubble.rememberAnswer(nil)
        }
        state.apply(event)
        if !state.paused { pauseDeadline = nil }
        let message: String?, lost = displaced.map { "\nNot started: " + $0 } ?? ""
        switch event {
        case .action: message = Bubble.taskTitle(text)
        case .fail: message = SessionNotice.failure(failure ?? Failure("Unknown")) + lost
        case .stop: message = SessionNotice.stop(text ?? "") + lost
        default: message = text
        }
        bubble.render(state.phase,message,confirming:state.active && state.phase == .waiting && loop?.timedReview != true,active:busy,paused:state.paused,
                      microphoneMuted:voice && busy ? loop?.microphoneMuted : nil,title:busy ? taskTitle : nil,goal:loop?.title)
        bubble.restoreDraft(unsent)
        #if DEBUG
        if renderOffscreen { return }
        #endif
        if busy != wasActive { shortcut.enableStop(busy) }
        bubble.show()
    }
    func open(_ initial: String? = nil, control: Loop.StartControl) {
        #if DEBUG
        if rehearsal?.over == true { return }
        #endif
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
        if control != .textField { typedOnly = false }
        guard loop == nil else {
            if let initial { pendingStart = Self.adding(initial,to:pendingStart) }
            return
        }
        do {
            guard credentials.available else {
                if let initial { bubble.restoreDraft(initial); needsSetup(); return }
                bubble.showUnconfigured { [weak self] in self?.needsSetup() }
                return
            }
            let enabled = try startsWithMicrophone(control)
            try Loop.preflight(mic:enabled)
            queuedWindow = initial == nil ? nil : DesktopSafety.activeWindow()
            if credentials.usingTemporary {
                try start(try credentials.current(),initial:initial,control:control,enabled:enabled)
            } else {
                waitForKey(initial:initial,read:{
                    try await Task.detached(priority:.userInitiated) { try Vault().read() }.value
                },start:{ [weak self] key in
                    guard let self else { return }
                    // A headset may disappear while the Mac waits for a password.
                    // Never turn on a mic for a request that began text-only.
                    let voice = try enabled && startsWithMicrophone(control)
                    try Loop.preflight(mic:voice)
                    try self.start(key,initial:initial,control:control,enabled:voice)
                })
            }
        } catch { failedStart(initial,error) }
    }

    // A replaced app can need a new macOS Keychain decision. Keep the strip
    // responsive. A reply arriving after Stop can never open capture or input.
    private var openingKey: Task<Void,Never>?
    func waitForKey(initial: String?, read: @escaping @MainActor () async throws -> String?,
                    start: @escaping @MainActor (String?) throws -> Void) {
        guard openingKey == nil else { return }
        queued = initial
        update(.open,"Waiting for Keychain…")
        openingKey = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result: Result<String?,Error>
            do { result = .success(try await read()) }
            catch { result = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            openingKey = nil
            do { try start(result.get()) }
            catch { failedStart(initial,error) }
        }
    }

    private func start(_ value: String?, initial: String?, control: Loop.StartControl, enabled: Bool) throws {
        guard let key = value, !key.isEmpty else { throw SessionIssue.credential }
        let log = try EventLog(url:Self.logs.appendingPathComponent(UUID().uuidString+".jsonl"),secret:key)
        let executor = try TandemInput.Executor()
        let session = Loop(executor:executor,log:log,startControl:control)
        session.memory = memory
        session.settings.effort = ModelSettings.Effort(rawValue:UserDefaults.standard.string(forKey:"effort") ?? "") ?? .medium
        // Experiment, off unless set. Delete the default to roll back.
        session.settings.observeChange = UserDefaults.standard.bool(forKey:"observeChange")
        var request: Request = enabled ? .mic : .text("")
        #if DEBUG
        try confineRehearsal(session)
        constrainReview?(session)
        if let reviewRequest {
            guard enabled else { throw Failure("Enable Voice for recorded playback") }
            request = reviewRequest(session)
        }
        #endif
        attach(session,executor:executor,voice:enabled)
        queued = initial
        bubble.show(focus:initial == nil)
        Task { await serve(log) { try await run(request,key:key,seconds:limits.outerSeconds) } }
    }

    private func failedStart(_ initial: String?, _ error: Error) {
        queued = initial
        update(.fail,nil,failure:error)
        // Missing audio must never force someone who wants to type back into setup.
        if (error as? SessionIssue) == .microphoneMissing || (error as? SessionIssue) == .microphonePermission ||
            error is Vault.Status { bubble.show(focus:true) }
        else { needsSetup() }
    }

    // One session from its first connection to its end. Tests replace only the connection.
    func serve(_ log: any SessionLog, _ session: () async throws -> String) async {
        let own = loop
        do {
            let result = try await session()
            if busy, loop === own { update(.stop,result == "REFUSED" ? "Declined. Nothing approved." : result) }
        } catch {
            if busy, loop === own {
                log.write("local",["type":"failure","reason":log.safe(String(describing:error))])
                update(.fail,nil,failure:error)
            }
        }
        #if DEBUG
        // One session per rehearsal. Words waiting for a next one stay unsent.
        if let rehearsal { pendingStart = nil; rehearsal.end(.ended,"session-over") }
        #endif
        if loop === own { detach() }
    }

    // Takes physical input into account from here on, and sends the waiting request once.
    private func connected() {
        guard state.active else { return }
        ready = true
        listen()
        if let queued {
            self.queued = nil
            send(queued,origin:queuedWindow,delayed:true)
            queuedWindow = nil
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
        let start = clock.now, limits = limits
        guard limits.standby != nil || limits.idleEnd != nil else { return }
        idle = Task { [weak self,clock] in
            do {
                if let standby = limits.standby {
                    try await clock.sleep(until:start + standby)
                    guard let self, !Task.isCancelled, state.phase == .listening || state.phase == .thinking else { return }
                    loop?.standby(true)
                    update(.ready,voice ? "On standby. Type to continue, or speak with the mic on." : "On standby. Type to continue.")
                }
                guard let end = limits.idleEnd else { return }
                try await clock.sleep(until:start + end)
                guard let self else { return }
                if !Task.isCancelled, state.phase == .listening { stop("Idle session ended") }
            } catch {}
        }
    }
    private func thinking() {
        guard state.active else { return }
        idle?.cancel()
        loop?.standby(false)
        if !writing { bubble.releaseFocus() }
        update(.request,"Working on your request…")
    }
    private(set) var afterReview: String?   // Words typed at an open review that were not Yes or No.
    // The words go on only in the session they were typed in, while it is still running. After
    // Stop, a detach or a new session they are dropped: they never open a session or join another.
    private func continueAfterReview(_ words: String, in session: Loop?) {
        guard let session, loop === session, state.active, !state.paused, !decision.pending else { return }
        send(words)
    }
    private func send(_ text: String, origin: AXUIElement? = nil, delayed: Bool = false) {
        if decision.pending {
            if keys.holdForReturnRelease(text) { return }
            // Only Yes approves. Anything else denies the action. Words other than Yes or No are
            // the user's next request: they go on once the denial is recorded, and whatever the
            // model then wants to send is reviewed again.
            let word = text.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
            if !["yes","no"].contains(word) { afterReview = text }
            decision.respond(text)
            return
        }
        guard state.active else { open(text,control:.textField); return }
        // Capture at Return. A later connection may open on a different window.
        let window = delayed ? origin : (loop?.usesDesktop == true ? DesktopSafety.activeWindow() : nil)
        guard ready, let loop else {
            queuedWindow = queued == nil ? window : nil
            queued = Self.adding(text,to:queued)
            return
        }
        // Too long for one message: nothing is sent or cut. The words stay in the field.
        guard text.count <= LiveBrain.typedLimit else {
            bubble.restoreDraft(text)
            update(.note,"That is too long to send in one piece. Nothing was sent. Shorten it or send it in parts.")
            return
        }
        // While a request runs, typed words steer it. The running batch is revoked first.
        let working = state.phase != .listening
        thinking()
        submissions += 1
        let id = submissions
        waiting.append(Submission(id:id,text:text))
        Task {
            do {
                let sent = working ? try await loop.steer(text,origin:window) : try await loop.submit(text,origin:window)
                guard self.loop === loop else { return }
                // A newer request carries the earlier ones in its note.
                if sent { waiting.removeAll { $0.id <= id } }
                // The turn that overtook this one has already gone out with it.
                else if loop.responseInFlight { waiting.removeAll { $0.id == id } }
                else if let i = waiting.firstIndex(where:{ $0.id == id }) { waiting[i].held = true }
            } catch {
                // An ended session gave its words back, or dropped them on Stop, when it ended.
                guard self.loop === loop else { return }
                if state.active { loop.stop("Couldn’t submit the request",failure:error); return }
                // The user took over before the session saw these words.
                guard let i = waiting.firstIndex(where:{ $0.id == id }) else { return }
                waiting.remove(at:i)
                if bubble.draft.isEmpty { bubble.restoreDraft(text) } else { update(.note,"Not started: " + text) }
            }
        }
    }
    // Sleep between the open card of a send and its press ends that attempt. The model hears it once the Mac is
    // awake, with the screen as it is then.
    @objc private func systemWillSleep() { decision.systemWillSleep() }
    @objc private func systemDidWake() {
        loop?.macIsAwake()      // Before the card or the result it holds is released.
        decision.systemDidWake()
        reviewExecutor?.macIsAwake()
    }
    // A callback from an ended session must not reach the next one, so each checks that its
    // session is still the one attached.
    func attach(_ session: Loop, executor: TandemInput.Executor, voice: Bool) {
        loop = session
        reviewExecutor = executor
        self.voice = voice
        afterReview = nil
        keys = PanelKeys()
        physical = PhysicalInput(now:clock.now)
        physical.quiet = quiet
        approvedByCard = false
        clickedApproval = false
        cardPress = false
        update(.open,"Connecting…")
        executor.panelInput = { [weak self, weak session] input in
            guard let self, let session, self.loop === session else { return false }
            let handled = self.handle(input)
            if !handled { session.recordTakeover(input.kind) }
            return handled
        }
        executor.sleptSinceCard = { [weak self] in self?.decision.overslept == true }
        executor.dozing = { [weak self] in self?.decision.dozing == true }
        session.clearPointers = { [weak self, weak session] points in
            guard let self, let session, loop === session else { return false }
            return bubble.clear(points)
        }
        let boundary = session.beforeEvent
        session.beforeEvent = { [weak self] event in
            if let x = event.x, let y = event.y,
               self?.bubble.controlInput(.init(kind:.mouseDown,time:0,x:x,y:y)) == true {
                throw SessionIssue.controls
            }
            try boundary?(event)
        }
        // The keys belong to the app in front. The words in Tandem's field stay there.
        let act = session.beforeAct
        session.beforeAct = { [weak self] next in
            if let self, bubble.editing { bubble.releaseFocus() }
            try act?(next)
        }
        session.tasksEnabled = true
        // Someone is typing, or has unfinished words there. An empty field with the focus holds nothing back.
        session.editingRequest = { [weak self] in
            guard let self, bubble.editing else { return false }
            return clock.now < physical.typingUntil || !bubble.draft.isEmpty
        }
        session.scratchpad = { [weak self, weak session] operation in
            guard let self, let session, loop === session, state.active else { return nil }
            return bubble.scratchpad(operation)
        }
        session.onTitle = { [weak self, weak session] _ in
            guard let self, let session, loop === session, busy, !decision.pending else { return }
            update(.note,nil)
        }
        session.onGap = { [weak self, weak session] gone in
            guard let self, let session, loop === session, busy || state.paused else { return }
            if gone { update(.request,"Reconnecting…") }
            // The first connection dropped before it was ready. This one is the start.
            else if !ready { connected() }
            else {
                update(.ready,nil)
                // Requests the old connection never sent go out now.
                if !waiting.isEmpty, !state.paused { thinking() }
            }
        }
        session.onNotice = { [weak self, weak session] text in
            guard let self, let session, loop === session else { return }
            update(.note,text)
        }
        session.describeConfirmation = true
        session.speakerEnabled = voice
        session.onReady = { [weak self, weak session] in
            guard let self, let session, loop === session else { return }
            connected()
        }
        session.onResumeSpeech = { [weak self, weak session] in
            guard let self, let session, loop === session else { return }
            recovery?.cancel()
            update(.resume,nil)
        }
        session.onSpeechStandby = { [weak self, weak session] in
            guard let self, let session, loop === session, state.active, !decision.pending else { return }
            update(.ready,"Listening…")
            armIdle()
        }
        session.onSpeech = { [weak self, weak session] in
            // Words go to the model. Only its stop, or the user's hands, end an open card.
            guard let self, let session, loop === session, !decision.pending else { return }
            thinking()
            // A transcript may have no delegated response. Keep normal idle limits.
            armIdle()
        }
        session.onResponseActivity = { [weak self, weak session] active in
            guard let self, let session, loop === session else { return }
            // A turn went out, and its note carried what had been overtaken.
            if active { waiting.removeAll(where:\.held) }
            guard state.active else { return }
            if active {
                idle?.cancel()
                if loop?.onStandby == true { thinking() }
            } else if state.phase == .thinking || state.phase == .listening { armIdle() }
            // The turn ended after an action, without words. Nothing is running, so the panel stops showing the action.
            else if state.phase == .acting, !decision.pending, session.betweenCalls { listen() }
        }
        session.onRecovery = { [weak self, weak session] status in
            guard let self, let session, loop === session, state.active, !state.paused, !decision.pending else { return }
            update(.request,status)
        }
        session.onAct = { [weak self, weak session] in
            guard let self, let session, loop === session, state.active else { return }
            idle?.cancel()
            loop?.standby(false)
            // Typing into Tandem is taking over. A field that only has the focus is not.
            if bubble.editing, clock.now < physical.typingUntil {
                session.yieldToEditor()
                return
            }
            update(.action,session.actionPhrase.isEmpty ? taskTitle : session.actionPhrase)
        }
        // The line goes back to the task until the next action.
        session.onActEnd = { [weak self, weak session] in
            guard let self, let session, loop === session, state.active, state.phase == .acting, !decision.pending else { return }
            update(.note,nil)
        }
        session.onVoiceReply = { [weak self, weak session] answer in
            guard let self, let session, loop === session, state.active, state.phase == .thinking || state.phase == .listening else { return }
            // A silent delegation can complete just as the user starts a follow-up.
            // It has no new message for the panel and cannot erase the last result.
            if !answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
               !session.waitingForWatchResult { bubble.rememberAnswer(answer) }
            update(.ready,answer)
            armIdle()
        }
        // An answer spoken over an open card is kept and shown after it.
        session.onAnswer = { [weak self, weak session] answer in
            guard let self, let session, loop === session, state.active else { return }
            // A silent delegation can complete just as the user starts a follow-up.
            // It has no new message for the panel and cannot erase the last result.
            if !answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
               !session.waitingForWatchResult { bubble.rememberAnswer(answer) }
            guard !decision.pending else { return }
            update(.ready,answer)
            armIdle()
        }
        session.onApprovedBatchEnd = { [weak self, weak session] in
            guard let self, let session, loop === session else { return }
            approvedByCard = false
            clickedApproval = false
        }
        session.onRequestStop = { [weak self, weak session] in
            guard let self, let session, loop === session else { return }
            bubble.rememberAnswer(nil)
            recovery?.cancel()
            queued = nil
            waiting = []
            approvedByCard = false
            clickedApproval = false
            decision.resolve(false)
            keys.endDecision()
            if state.paused { update(.resume,nil) }
        }
        session.onPause = { [weak self, weak session] task in
            guard let self, let session, loop === session, state.active else { return }
            // Taking over ends when the hands are still, in every phase. Work goes on with a fresh look. An open
            // card is work: that attempt is cancelled, before or after this call, and the model decides again.
            let working = [.acting,.thinking,.waiting].contains(state.phase) || session.speechPending
            // Nothing was running, so nothing is rechecked. Only the watch checks go on after the quiet.
            let watching = !decision.pending && session.onlyWatching
            approvedByCard = false
            clickedApproval = false
            decision.resolve(false)
            keys.endDecision()
            queued = nil
            let summary = task.isEmpty || watching ? "" : String(task.prefix(86)) + "\n"
            update(.pause,summary + (watching ? "You have control. Watches resume when input is quiet. Stop ends the session." :
                "You have control. Screen sharing continues. Stop ends the session."))
            recovery?.cancel()
            scheduleRecheck(looks:working && !watching)
            idle?.cancel()
            guard let pauseEnd = limits.pauseEnd else { return }
            let deadline = clock.now.advanced(by:pauseEnd)
            pauseDeadline = deadline
            idle = Task { [weak self,clock] in
                do { try await clock.sleep(until:deadline) } catch { return }
                guard let self, !Task.isCancelled, state.paused, pauseDeadline == deadline else { return }
                stop("Paused session ended after five minutes")
            }
        }
        session.onStop = { [weak self, weak session] reason in
            guard let self, let session, loop === session else { return }
            decision.resolve(false)
            if let failure = session.stopFailure {
                update(.fail,nil,failure:failure)
            } else { update(.stop,reason) }
        }
    }
    private func scheduleRecheck(looks: Bool) {
        recovery = Task { [weak self, weak loop, clock] in
            while !Task.isCancelled {
                guard let until = self?.physical.quietUntil else { return }
                do { try await clock.sleep(until:until) } catch { return }
                guard !Task.isCancelled, let self, let loop, self.loop === loop, state.paused else { return }
                guard clock.now >= physical.quietUntil else { continue }
                // While the connection is being rebuilt there is nothing to resume yet. Keep waiting.
                guard physical.released, !(bubble.editing && !bubble.draft.isEmpty), !menuOpen, !loop.reconnecting else {
                    do { try await clock.sleep(until:clock.now + .milliseconds(100)) } catch { return }
                    continue
                }
                guard loop.resume(control:.quiet) else { return }
                idle?.cancel()
                update(.resume,nil)
                if !looks { armIdle(); return }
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

    func run(_ request: Request, key: String, seconds: Int?) async throws -> String {
        guard let loop, state.active else { throw CancellationError() }
        return try await loop.start(request,key:key,seconds:seconds,denyRisky:false) { [weak self, weak loop] label in
            guard let self, let loop, self.loop === loop else { return false }
            return await confirm(label)
        }
    }
    func detach() {
        if busy { update(.stop,"Stopped") }
        recovery?.cancel()
        idle?.cancel()
        afterReview = nil
        decision.resolve(false)
        loop = nil
        reviewExecutor = nil
        queued = nil
        ready = false
        if let text = pendingStart {
            pendingStart = nil
            open(text,control:.textField)
        }
    }
    func stop(_ reason: String = "Stopped", control: Loop.StopControl? = nil) {
        afterReview = nil
        if let control, stopCard(control) { return }
        decision.resolve(false)
        if let openingKey {
            openingKey.cancel()
            self.openingKey = nil
            if let queued { waiting.append(Submission(id:submissions,text:queued)) }
        }
        if busy, let loop { loop.stop(reason,control:control) }
        else { update(.stop,reason) }
    }
    // Stop on an open card, timed or Yes/No, declines that card and nothing more. The model keeps its turn.
    // Without a card Stop ends the session.
    // One press of the shortcut can arrive by two routes, so the other route's copy is not a second press.
    private var cardStop: (control: Loop.StopControl, at: ContinuousClock.Instant)?
    private func stopCard(_ control: Loop.StopControl) -> Bool {
        let shortcuts: [Loop.StopControl] = [.inputTap,.globalShortcut,.panelShortcut]
        if !decision.pending, let last = cardStop, last.control != control, clock.now - last.at < .milliseconds(500),
           shortcuts.contains(last.control), shortcuts.contains(control) { return true }
        cardStop = nil
        guard decision.pending, [.button,.menu,.panelShortcut,.globalShortcut,.inputTap].contains(control) else { return false }
        cardStop = (control,clock.now)
        decision.resolve(false,source:.button)
        return true
    }
    func confirm(_ label: String) async -> Bool {
        #if DEBUG
        if denyForMeasurement { return false }
        #endif
        guard state.active else { return false }
        var presentation: any CountdownPanel = bubble
        #if DEBUG
        if renderOffscreen, let offscreenCountdown { presentation = offscreenCountdown }
        #endif
        return await ask(label,panel:presentation)
    }

    private func ask(_ label: String, panel: any CountdownPanel) async -> Bool {
        let own = loop
        reviewing = true
        defer { reviewing = false }
        let sendEarly: () -> Void = { [weak self] in self?.decision.resolve(true,source:.tab) }
        // A bare Tab belongs to the visible review. Reserve it even on a
        // manual card so it cannot change the target or count as takeover.
        func manualTab() {
            let remind: () -> Void = { [weak self] in
                guard let self, decision.pending else { return }
                bubble.requireExplicitReview(label)
            }
            bubble.reviewShortcut = remind
            shortcut.reviewTab(remind)
        }
        let timed = own?.timedReview == true, listening = voice && own?.microphoneMuted == false
        let yes: Bool
        if timed {
            bubble.reviewShortcut = sendEarly
            update(.confirm,nil)
            let seconds = own?.reviewSeconds ?? Decision.seconds
            panel.beginCountdown(label,seconds:seconds,at:own?.reviewPoint)
            defer { panel.endCountdown() }
            bubble.showReviewMic(listening:listening)
            bubble.showTab(works:shortcut.reviewTab(sendEarly))
            panel.countdown(seconds)
            own?.reviewShown(timed:true)
            yes = await decision.ask(seconds:seconds) { panel.countdown($0) }
        } else {
            manualTab()
            own?.explicitReview()
            update(.confirm,label + "\n\(Decision.explicitHint)")
            bubble.showReviewMic(listening:listening)
            // Observe AppKit visibility on the next main-actor turn. Never
            // wait for this observation or use it to authorize an action.
            let observation = Task { @MainActor [weak self,weak own] in
                guard let self, !Task.isCancelled, decision.pending, bubble.explicitReviewVisible else { return }
                own?.reviewShown(timed:false)
            }
            defer { observation.cancel() }
            yes = await decision.ask()
        }
        bubble.reviewShortcut = nil
        shortcut.reviewTab(nil)
        // Words set aside at this review belong to it alone. They are taken here on every way
        // out, so none can wait for a later review or a later session.
        let words = afterReview
        afterReview = nil
        if let loop, loop !== own { return false }
        // Escape can arrive after the timer resolved its continuation
        // but before this task resumed. It still cancels, and so does the
        // model's stop, which cancels this task.
        let escaped = reviewExecutor?.reviewOpen == true && reviewExecutor?.reviewEscapePressed == true
        let stopped = Task.isCancelled
        let approved = yes && !escaped && !stopped
        if escaped { own?.reviewSource = "escape" }
        else { own?.reviewSource = decision.source.rawValue }
        keys.endDecision()
        if approved || !writing { bubble.releaseFocus() }
        guard state.active else { return false }
        if escaped || stopped { update(.deny,"Cancelled. Nothing ran.") }
        else if !yes && decision.expired {
            own?.reviewExpired()
            update(.deny,"Review expired. No action taken.")
        }
        else if !yes && decision.source == .interrupted {
            update(.deny,"Review interrupted. Nothing ran.")
        }
        else if yes { update(.yes,"Approved. Checking the target…") }
        else { update(.deny,"Declined. Nothing was sent, deleted or paid. The session is open.") }
        if !yes, let words, let own {
            // After this returns the denial is recorded for the request it belongs to. Then the words go.
            Task { @MainActor [weak self, weak own] in self?.continueAfterReview(words,in:own) }
        }
        approvedByCard = approved
        reviewExecutor?.approvedPressRan = false
        if !approved { clickedApproval = false }
        return approved
    }
    // Letters are going into Tandem's field right now. The field keeps the keyboard, so none lands in another app.
    private var lettersUntil: ContinuousClock.Instant?
    private var writing: Bool { bubble.editing && lettersUntil.map { clock.now < $0 } == true }
    // The user types while a send counts down: a takeover, from the first letter.
    // A Yes/No card stays, because its answer can be typed.
    private func correcting() -> Bool {
        guard decision.pending, let loop, loop.timedReview else { return false }
        loop.yieldToEditor()
        return true
    }
    func handle(_ e: ObservedInput) -> Bool {
        guard !e.isOurs else { return true }
        if let reason = keys.stopReason(e) { stop(reason,control:.inputTap); return true }
        let release = e.kind == .keyUp || physical.releases(e)
        physical.observe(e,now:clock.now)
        // A press on the card belongs to it until the button comes up, also when the card has gone meanwhile.
        let own = cardPress && [.mouseUp,.mouseDrag].contains(e.kind)
        // A pinned note is outside the card, so a click on it cancels a send that counts down (SPEC 2.1). The note gets the click too.
        let noted = e.kind == .mouseDown && decision.pending && loop?.timedReview == true && bubble.noteInput(e)
        if e.kind == .mouseDown { cardPress = decision.pending && !noted && bubble.controlInput(e) }
        else if e.kind == .mouseUp { cardPress = false }
        if e.keyCode == Keys.escapeKeyCode, reviewExecutor?.reviewOpen == true || decision.pending {
            if e.kind == .keyDown && !e.repeated { decision.resolve(false,source:.escape) }
            return true
        }
        let letter = e.kind == .keyDown && e.keyCode != Keys.codes["return"] && e.keyCode != Keys.codes["tab"] && bubble.controlInput(e)
        if letter { lettersUntil = clock.now + physical.quiet.keys }
        // Until the startup frame and input monitors are ready there is
        // no work to revoke. Local emergency shortcuts were handled above.
        if !ready || state.paused { return true }
        if own { return true }
        // Moving the pointer alone stops no send until its press has run. The hand that clicked Yes still moves after it.
        if e.kind == .mouseMove, reviewing || clickedApproval || (approvedByCard && reviewExecutor?.approvedPressRan == false) { return true }
        // Letting go of a key that was held when the card ended takes over nothing.
        if approvedByCard && release { return true }
        // A click into the text field during an action takes control first, so
        // nothing Tandem is typing can land in the user's draft.
        if state.phase == .acting || state.phase == .thinking, e.kind == .mouseDown, bubble.fieldInput(e) { return false }
        if keys.reviewTab(e,active:decision.pending || shortcut.tabActive) { return true }
        if keys.mustYield(e, phase:state.phase) { return false }
        if decision.pending, keys.decisionReturn(e, inPanel:bubble.controlInput(e)) {
            decision.respond("yes")
            return true
        }
        if e.kind == .keyDown && !e.repeated {
            if state.phase == .listening || decision.pending {
                let shortcut = Shortcut(rawValue:UserDefaults.standard.integer(forKey:"shortcut")) ?? .control
                if shortcut.matches(e) { return true }
            }
        }
        if e.kind == .flagsChanged || e.kind == .keyUp { return true }
        if noted { return false }
        if (e.kind == .mouseDown || e.kind == .mouseUp), bubble.controlInput(e) { return true }
        if letter, correcting() { return true }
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
    private var tabDown = false
    // Carbon dispatches on press. The matching release can arrive during execution.
    mutating func reviewTab(_ e: ObservedInput, active: Bool) -> Bool {
        guard !e.isOurs, e.keyCode == Keys.codes["tab"] else { return false }
        if e.kind == .keyUp {
            defer { tabDown = false }
            return tabDown
        }
        guard e.kind == .keyDown else { return false }
        tabDown = active && e.flags & Keys.flags(for:["cmd","shift","option","control"]) == 0
        return tabDown
    }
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

// How long the user's hands must be still before Tandem looks again.
// These are starting values for live trials: about 1.2 s after the pointer and
// 2 s after keys. `defaults write` of quietPointerMs / quietKeysMs recalibrates them.
struct QuietTiming: Equatable {
    var pointer = Duration.milliseconds(1200)
    var keys = Duration.milliseconds(2000)
    static let floor = 100, ceiling = 10_000
    static func saved(_ defaults: UserDefaults = .standard) -> QuietTiming {
        var timing = QuietTiming()
        func read(_ key: String) -> Duration? {
            guard let ms = defaults.object(forKey:key) as? Int else { return nil }
            return .milliseconds(min(max(ms,floor),ceiling))
        }
        if let value = read("quietPointerMs") { timing.pointer = value }
        if let value = read("quietKeysMs") { timing.keys = value }
        return timing
    }
}

struct PhysicalInput {
    var quiet = QuietTiming()
    private var held = Set<UInt16>()
    private var pointerDown = false
    private(set) var quietUntil: ContinuousClock.Instant
    private(set) var typingUntil: ContinuousClock.Instant
    init(now: ContinuousClock.Instant = .now) { quietUntil = now; typingUntil = now }
    private var modifiers: UInt64 = 0

    mutating func observe(_ e: ObservedInput, now: ContinuousClock.Instant = .now) {
        guard !e.isOurs else { return }
        // A key can go down and up between two polls. Leave room for the
        // next character even when all keys are momentarily up.
        let typing = [.keyDown,.keyUp,.flagsChanged].contains(e.kind)
        let deadline = now.advanced(by:typing ? quiet.keys : quiet.pointer)
        quietUntil = max(quietUntil, deadline)
        if typing { typingUntil = max(typingUntil, deadline) }
        modifiers = e.flags & Keys.flags(for:["cmd","shift","control","option","fn"])
        switch e.kind {
        case .keyDown: if let key = e.keyCode { held.insert(key) }
        case .keyUp: if let key = e.keyCode { held.remove(key) }
        case .mouseDown, .mouseDrag: pointerDown = true
        case .mouseUp: pointerDown = false
        default: break
        }
    }

    // A modifier that comes up. One that goes down adds a flag.
    func releases(_ e: ObservedInput) -> Bool {
        e.kind == .flagsChanged && e.flags & Keys.flags(for:["cmd","shift","control","option","fn"]) & ~modifiers == 0
    }
    var released: Bool {
        held.isEmpty && modifiers == 0 && !pointerDown
    }
}
