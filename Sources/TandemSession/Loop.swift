import AppKit
import AVFoundation
import TandemCapture
import TandemLive
import TandemCore
import TandemInput
import TandemMemory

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
        // Nothing can resume while the connection is being rebuilt.
        guard paused, stopped == nil, executor.stopReason == nil, !reconnecting, let brain else { return false }
        ticket = executor.generation
        releasedAt = executor.lastInputTime
        brain.resume()
        if onlyWatching { brain.rearm() }
        // Hands off alone does not end standby when there is no request to go on with.
        if !onlyWatching || control != .quiet { onStandby = false }
        onlyWatching = false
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

    // MARK: Tasks, watches and renewal

    // The app turns this on. A harness run keeps one request and no task list.
    public var tasksEnabled = false
    package var clock: any SessionClock = SystemSessionClock()
    package lazy var board = TaskBoard(clock:clock)
    package var ledger = EffectLedger()
    package lazy var policy = RenewalPolicy(clock:clock)
    package lazy var gaps = GapLog(clock:clock)
    // Counts every request, typed or spoken. `history` keeps only the newest 20 for a new connection.
    private var requestNumber = 0
    private var history = [(text: String, spoken: Bool)]()
    package var requests: [String] { history.map(\.text) }
    public var onTitle: ((String?) -> Void)?     // The task to show in the composer.
    public var onGap: ((Bool) -> Void)?          // True while there is no connection.
    public var onNotice: ((String) -> Void)?
    // The goal being worked on now: the one the model last touched, or the one a wake is checking.
    private var currentTask: String?
    public var title: String? {
        guard tasksEnabled else { return nil }
        let open = board.open
        return (open.first { $0.id == currentTask } ?? open.first { $0.state == .active } ?? open.first)?.goal
    }
    public var reconnecting: Bool { tasksEnabled && gaps.current }
    // The user said No to an action. It stays denied, across a reconnect too, until they ask again.
    package private(set) var denialStanding = false
    private var liveness = Liveness()
    public var openTasks: Int { tasksEnabled ? board.open.count : 0 }
    // The check now running. sent: its request has gone out.
    private var waking: (acts: Int, sent: Bool)?
    // The user took the Mac while a watch was open and nothing else was going on. After the
    // quiet its checks go on. There is no request to recheck.
    package private(set) var onlyWatching = false
    private var restedAtLoss = false     // The same, when the connection was lost.
    private var watchOpen: Bool { tasksEnabled && board.open.contains { $0.state == .waiting } }
    private var wakeTask: Task<Void,Never>?
    private var renewing = false
    private var strandedPeers = 0        // Replaced in a row, with no answer or request between.
    private var transportLost = false
    private var lastEffect: String?
    private var effects = 0

    private func noteRequest(_ text: String) {
        guard tasksEnabled else { return }
        if !text.isEmpty, history.last.map({ $0.spoken || $0.text != text }) ?? true { addRequest(text,spoken:false) }
        denialStanding = false
        strandedPeers = 0
        finishCheck()
        board.userSpoke()
    }
    private func addRequest(_ text: String, spoken: Bool) {
        requestNumber += 1
        history = (history + [(text,spoken)]).suffix(20)
    }

    package func attachTasks(_ live: LiveBrain) {
        guard tasksEnabled else { return }
        live.appTools = ["tasks"]
        live.appTool = { [weak self, weak live] _, json, user in
            guard let self else { return ["status":"failed"] }
            // A host may claim completion before attempting its first desktop action.
            if !user { expireWatches(clock.now) }
            let result = board.handle(json:json,turn:user ? .user : .hostWake,request:requestNumber,
                                      unseen:live?.changedSinceShot == true)
            if result["status"] as? String == "ok", let task = result["task"] as? Object {
                live?.noteProgress()
                if user { requestTasked = true }
                currentTask = task["id"] as? String
                if let item = board.items.first(where:{ $0.id == currentTask }) { recordGoal(item,user:user) }
            }
            onTitle?(title)
            return result
        }
        // A spoken request gets its number with its first words, before a task can be made from
        // it. Later words update that entry.
        var heard = 0
        live.onSpokenRequest = { [weak self] turn, words in
            guard let self else { return }
            if turn != heard { addRequest(words,spoken:true) }
            else if let last = history.lastIndex(where:\.spoken) { history[last].text = words }
            heard = turn
        }
        live.onRefused = { [weak self] in self?.denialStanding = true }
        // Results queued on this connection with no sign yet that the service has them.
        var unproven = [(effect: String, after: Int)]()
        live.onResultSent = { [weak self] create in
            if let id = self?.lastEffect { unproven.append((id,create)) }
        }
        live.onDelivered = { [weak self] create in
            for item in unproven where item.after < create { self?.ledger.delivered(callID:item.effect) }
            unproven.removeAll { $0.after < create }
        }
    }

    // What the user says and what the model answers.
    package func attachRequests(_ live: LiveBrain) {
        live.onSpeech = { [weak self] in self?.noteRequest(""); self?.onSpeech?() }
        guard let onAnswer else { return }
        live.onAnswer = { [weak self, weak live] answer in
            self?.strandedPeers = 0
            // A spoken request has no record yet. Give it one so it can be recalled later.
            if let self, let live, taskEntry == nil, !requestTasked, !live.hostTurn, !live.currentRequest.isEmpty {
                beginEntry(live.currentRequest)
            }
            self?.settleEntry(answer:answer,refused:live?.refusedCurrent == true)
            self?.onTitle?(self?.title)
            self?.log.write("local", ["type":"answer","text":answer])
            onAnswer(answer)
        }
    }

    // Before any batch reaches the Mac: an action that may already have happened
    // before a lost connection is held back once, so the model looks first.
    package func guardEffect(_ act: Act, approved: Bool) -> BatchResult? {
        func held(_ note: String) -> BatchResult {
            BatchResult(Array(repeating:.skipped,count:max(1,act.commands.count)),note:note)
        }
        // A refusal is a result too, so its receipt is proved the same way.
        effects += 1
        lastEffect = "e\(effects)"
        // A check can outlast its watch. Nothing it asks for runs after the user's time limit,
        // unless the user just approved that single goal. An unscoped action from a
        // mixed check must wait for a fresh check of the remaining goals.
        if brain?.hostTurn == true, !approved || board.checkingSeveral {
            expireWatches(clock.now)
            if let note = board.checkRefusal() {
                log.write("local",["type":"effect_held","reason":"watch_over"])
                return held(note)
            }
        }
        switch ledger.check(act:act,callID:lastEffect!) {
        case .allow: break
        case .refuse(let note):
            log.write("local",["type":"effect_held","reason":"uncertain"])
            return held(note)
        case .requireApproval(let note):
            guard approved else {
                log.write("local",["type":"effect_held","reason":"approval"])
                return held(note)
            }
            ledger.approved(act:act)
        }
        ledger.begin(callID:lastEffect!,act:act,task:title,needsApproval:approved)
        return nil
    }
    package func effectFinished(_ result: BatchResult) {
        if let id = lastEffect { ledger.finish(callID:id,result:result) }
    }

    private func expireWatches(_ now: ContinuousClock.Instant) {
        for item in board.expire(now:now) {
            log.write("local",["type":"watch_expired","task":item.id])
            onNotice?("Stopped watching: " + item.goal)
            onTitle?(title)
        }
    }
    // A check is over. If the user, a new request or a lost connection cut it short, its
    // watches are still owed one. Call this before the brain drops the turn.
    private func finishCheck() {
        guard let check = waking else { return }
        waking = nil
        // The board tracks task progress per watch. Repeating wait is not progress.
        board.wakeEnded(progressed:brain.map { $0.acts > check.acts } ?? false,cutOff:!check.sent || brain?.idle != true)
    }

    // Called about once a second. A settled screen change or a timed check that
    // is due starts one model turn with a fresh screenshot. Nothing happens while
    // the user or the model is busy. A change seen meanwhile is reported only once,
    // so the watches waiting at that moment keep it for one check afterwards. It is only
    // a reason to look, never evidence.
    package func pump(changed: Bool, now: ContinuousClock.Instant) async {
        guard tasksEnabled, stopped == nil else { return }
        if changed {
            board.noteChange()
            brain?.changedSinceShot = true
        }
        guard let brain, !paused, !audio.confirming else { return }
        // No connection: keep the change for the next one instead of spending it on a dead link.
        guard !reconnecting, brain.idle else { return }
        finishCheck()
        expireWatches(now)
        var checks = board.owed(now:now)
        for item in board.due(now:now) where !checks.contains(where:{ $0.id == item.id }) { checks.append(item) }
        guard !checks.isEmpty else { return }
        board.wakeStarted(checks.map(\.id))
        currentTask = checks.first?.id
        onTitle?(title)
        waking = (brain.acts,false)
        log.write("local",["type":"watch_wake","tasks":checks.map(\.id)])
        do {
            let revisions = Dictionary(uniqueKeysWithValues:checks.map { ($0.id,$0.revision) })
            if try await brain.wake(board.wakeNote(for:checks),revisions:revisions) { waking?.sent = true }
            else { finishCheck() }
        } catch {
            finishCheck()   // No check went out. The board spaces the next try.
            log.write("local",["type":"watch_wake_failed"])
        }
    }

    private var lastPixels: [UInt32]?
    private var changing = false
    private var still = 0
    // True once the screen has changed and then held still for two samples.
    package func screenSettled(_ pixels: [UInt32]) -> Bool {
        defer { lastPixels = pixels }
        guard let last = lastPixels else { return false }
        if Capture.differs(last,pixels) { changing = true; still = 0; return false }
        guard changing else { return false }
        still += 1
        guard still >= 2 else { return false }
        changing = false
        return true
    }

    // The transport says it is down, or has wavered for 15 seconds. Treat it as a lost
    // connection so recovery starts. Without this a silent dead link would wait for ever.
    package func transport(_ link: TransportLink, now: ContinuousClock.Instant) {
        guard onAnswer != nil, stopped == nil, !renewing, !transportLost, let brain, liveness.lost(link,now:now) else { return }
        log.write("local",["type":"transport_lost","held":executor.heldCount])
        transportLost = true
        brain.close()
    }

    // After a reconnect: what must survive the old connection.
    package func restore(_ live: LiveBrain) {
        if denialStanding { live.carryRefusal() }
        live.carry(carried)
        if paused { live.startPaused(onlyWatching ? "" : (carried.last ?? requests.last ?? "")) }
        latest = live
    }
    // The newest connection's brain, kept through a gap for the requests it never sent.
    private var latest: LiveBrain?
    private var carried = [String]()
    // Sent requests only. The unsent ones go to the new connection as requests, so the history
    // must not present them as something the old one had.
    private var sentRequests: [String] {
        var sent = history, end = sent.count
        for request in carried.reversed() {
            // Only typed requests are carried. Speech heard since then is history.
            guard let last = sent[..<end].lastIndex(where:{ !$0.spoken }), sent[last].text == request else { continue }
            sent.remove(at:last)
            end = last
        }
        return sent.map(\.text)
    }
    private func sendCarried() {
        guard !paused, stopped == nil, !carried.isEmpty, let live = latest else { return }
        let arrival = ticket
        Task { [weak self] in
            do { try await live.sendCarried() }
            catch {
                // A takeover, a newer request or another drop keeps them for the next turn.
                guard let self, stopped == nil, latest === live, !paused, arrival == ticket, brain === live else { return }
                stop("Couldn’t submit the request",failure:error)
            }
        }
    }

    private func tick(_ session: Session) {
        transport(session.link,now:clock.now)
        tick()
    }

    private func tick() {
        if tasksEnabled, wakeTask == nil {
            // Sampled with no watch open too. Otherwise the first sample of a new watch would be
            // compared with an old screen, and a change from before it would count for it.
            var changed = false
            if let pixels = try? capture.fingerprint(region:boundary?.region) { changed = screenSettled(pixels) }
            wakeTask = Task { [weak self] in
                await self?.pump(changed:changed,now:self?.clock.now ?? .now)
                self?.wakeTask = nil
            }
        }
        considerRenewal()
    }

    package func considerRenewal() {
        guard onAnswer != nil, let brain, stopped == nil, !renewing, !transportLost else { return }
        // The old reply can no longer reach anything once its connection is gone. The check is still owed.
        // If new connections strand theirs too, it waits for the user's next request instead.
        if watchOpen, !paused, !audio.confirming, executor.heldCount == 0, strandedPeers < 3, brain.stranded {
            strandedPeers += 1
            log.write("local",["type":"peer_replaced","reason":"stranded_reply","count":strandedPeers])
            renewing = true
            brain.close()
            return
        }
        let busy = Busy(responseOpen:responseInFlight,toolInFlight:!brain.idle && !responseInFlight,
                        approvalOpen:audio.confirming,inputHeld:executor.heldCount > 0,
                        userActive:paused || speechPending)
        let decision = policy.decide(busy:busy,nextReady:true)
        guard decision == .swap || decision == .force else { return }
        log.write("local",["type":"renewal","forced":decision == .force])
        if decision == .force {
            // No time left to wait. Nothing queued or approved survives the swap.
            revokeWork()
            audio.confirming = false
        }
        renewing = true
        brain.close()
    }

    package func reconnected() {
        policy.up()
        gaps.restored()
        onGap?(false)
        log.write("local",["type":"reconnected","held":executor.heldCount])
        sendCarried()
    }

    // Runs one connection after another until Stop or an answer. After a loss it
    // waits, reconnects and tells the new connection what was open. It never
    // re-sends an action: the ledger holds back anything that may have landed.
    private func pauseInGap() {
        onlyWatching = restedAtLoss && watchOpen
        paused = true
        log.write("local",["type":"pause","control":"inputTap","during":"reconnect","held":executor.heldCount])
        onPause?(requests.last ?? "")
    }
    // While no connection exists, the user's input is noticed here. Esc twice still ends the session.
    package func absorbInput() {
        guard stopped == nil else { return }
        if let reason = executor.stopReason { stop(reason,control:.inputTap); return }
        guard !paused, executor.generation != ticket else { return }
        pauseInGap()
    }

    package func sustain(renew: Bool, deadline: ContinuousClock.Instant? = nil,
                         attempt: ([String]?) async throws -> String) async throws -> String {
        var seed: [String]?
        while true {
            do { return try await attempt(seed) }
            catch {
                if let stopped { return stopped }
                // Closing for a lost link or a swap cancels any tool still running.
                // Its interruption can reach us before the reader reports EOF.
                let cancelledTool = (transportLost || renewing) && !Task.isCancelled &&
                    (error is CancellationError || error as? InputFailure == .interrupted)
                let closed = cancelledTool || String(describing:error) == LiveBrain.closedMessage
                let retrying = seed != nil && !(error is SessionIssue) && !(error is InputFailure)
                guard renew, closed || retrying else { throw error }
                let planned = renewing, approvalOpen = audio.confirming
                // The user touched the Mac and the old connection never got to pause for it.
                let touched = !paused && executor.generation != ticket
                renewing = false
                transportLost = false
                // The old connection's deadline must not schedule anything for the next one.
                if planned { policy.ended() }
                liveness = Liveness()
                executor.cancelBatch()
                audio.confirming = false
                // A check cut short by the loss is owed again. It is not a request.
                if !reconnecting { restedAtLoss = !approvalOpen && (latest?.settled == true || latest?.checkingOnly == true || waking != nil) }
                finishCheck()
                if touched { pauseInGap() } else if !paused { ticket = executor.generation }
                ledger.connectionLost()
                gaps.lost()
                onGap?(true)
                log.write("local",["type":"connection_ended","planned":planned,"held":executor.heldCount])
                if !planned {
                    switch policy.lost() {
                    case .retry(let at):
                        // A harness deadline still counts while there is no connection.
                        let wake = deadline.map { min($0,at) } ?? at
                        do { try await clock.sleep(until:wake) } catch { return stopped ?? "Stopped" }
                        if stopped == nil, let deadline, clock.now >= deadline { stop("Timeout") }
                    case .needsYou:
                        stop("The connection was lost and could not be restored",failure:error)
                        return stopped ?? "Stopped"
                    case .stopped: return stopped ?? "Stopped"
                    }
                }
                if let stopped { return stopped }
                // Input that arrived while waiting to reconnect counts like any other takeover.
                absorbInput()
                if let stopped { return stopped }
                carried = latest?.unsentRequests ?? []
                seed = Seed.build(SeedInput(openTasks:board.seed(limitCharacters:6000),requests:sentRequests,
                                            uncertain:ledger.uncertainNote(),approvalWasOpen:approvalOpen))
                if denialStanding {
                    seed?.append("Before the connection ended the user declined an action. It stays declined. Do not try it again or reach the same effect another way unless the user asks again.")
                }
                if paused {
                    seed?.append("The user is using the Mac. Wait. The app will send a fresh screenshot when their hands are still.")
                }
            }
        }
    }

    // Long-term memory. Nil or disabled leaves every session as before.
    public var memory: MemoryStore?
    public let sessionID = UUID().uuidString
    private var taskEntry: String?
    private var requestTasked = false   // The model put this request on the task list.
    private func dropEntry() {
        guard let id = taskEntry else { return }
        taskEntry = nil
        try? memory?.forget(id)
    }
    // The one memory entry of each goal on the task list, and the goal it was last given. It is on
    // disk while the goal is open, so a crash leaves it for closeAbandoned. Entries are only ever
    // written from here, never read back into the list. An id stays here after the user forgets the
    // entry, so later changes find nothing to update and never write it again.
    private var goalEntries = [String:(id: String,goal: String)]()
    private func recordGoal(_ item: TaskBoard.Item, user: Bool) {
        if goalEntries[item.id] != nil {
            if user && item.state.isOpen { dropEntry() }   // The request was about a goal that has its own entry.
        } else if user, let id = taskEntry {
            taskEntry = nil   // The request became this goal. Its entry carries on.
            goalEntries[item.id] = (id,"")
        } else if item.state != .cancelled, let id = memory?.begin(item.goal,session:sessionID) {
            goalEntries[item.id] = (id,item.goal)
        }
        guard let entry = goalEntries[item.id] else { return }   // Off, refused or not saved. The next change tries again.
        if entry.goal != item.goal {
            do {
                try memory?.retitle(entry.id,item.goal)
                goalEntries[item.id]?.goal = item.goal
            } catch MemoryError.sensitive {
                // The new goal cannot be kept, and the old words no longer describe it.
                if let memory, (try? memory.forget(entry.id)) != nil { goalEntries[item.id] = nil }
                return
            } catch {}   // Off, forgotten or not saved. The session goes on.
        }
        // Only a task the model marked done, with its checked result, is remembered as finished.
        if item.state == .done { memory?.finish(entry.id,reason:.success,summary:item.result) }
        if item.state == .cancelled { memory?.finish(entry.id,reason:.cancelled) }
    }
    // What memory keeps when the model answers. An answer is not always a finished task:
    // a request can be waiting on a watch, declined, or stopped for lack of progress.
    package func settleEntry(answer: String, refused: Bool) {
        if tasksEnabled && requestTasked { dropEntry() }   // The task list records each goal on its own.
        else if refused || answer == LiveBrain.stalledAnswer { endEntry(.paused,summary:answer) }
        else { endEntry(.success,summary:answer) }
    }
    private func beginEntry(_ request: String) {
        if tasksEnabled && requestTasked { dropEntry() }
        requestTasked = false
        endEntry(.paused)
        guard !request.isEmpty else { return }
        taskEntry = memory?.begin(request, session: sessionID)
    }
    private func endEntry(_ reason: TaskEntry.Reason, summary: String? = nil) {
        guard let id = taskEntry else { return }
        taskEntry = nil
        memory?.finish(id, reason: reason, summary: summary)
    }

    // The user's Stop for the current task. The conversation, microphone
    // setting and screen share stay as they are. False if nothing could be stopped.
    @discardableResult public func stopTask(control: StopControl) -> Bool {
        guard stopped == nil, let brain else { return false }
        do { try brain.stopTask() }
        catch { stop("Couldn’t stop the task", control: control); return false }
        log.write("local", ["type":"task_stopped", "control":control.rawValue, "posts":executor.postedCount,
                            "held":executor.heldCount])
        return true
    }

    // A typed instruction during work. The running batch is revoked first, so
    // nothing queued for the old screen can land after it.
    @discardableResult public func steer(_ request: String) async throws -> Bool {
        guard let brain, stopped == nil else { throw SessionIssue.unavailable }
        try checkInput()
        if !paused {
            revokeWork()
            audio.confirming = false
            try brain.yieldToTypedRequest()
            log.write("local", ["type":"steer", "posts":executor.postedCount, "held":executor.heldCount])
        }
        return try await submit(request)
    }

    // True once the service has the request. False if the user took over or newer words came
    // first: it has not gone out, and the note with the next turn carries it.
    @discardableResult public func submit(_ request: String) async throws -> Bool {
        guard let brain, stopped == nil else { throw SessionIssue.unavailable }
        try checkInput()
        log.write("local", ["type":"request","text":request])
        beginEntry(request)
        noteRequest(request)
        let arrival = ticket
        do { try await brain.submit(request); return true }
        catch where stopped == nil && (paused || arrival != ticket) {
            // A replacement connection may have sent it while this one was still waiting.
            guard let now = self.brain, now !== brain else { return false }
            return !now.unsentRequests.contains(request)
        }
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
    var configuration: Object {
        var settings = settings
        if let memory, memory.enabled {
            // Pick up anything the user edited or removed in the file by hand.
            _ = try? memory.reload()
            settings.memory = true
            settings.memoryBriefing = memory.briefing()
        }
        if tasksEnabled { settings.extraTools = [TaskBoard.tool] }
        return Prompt.config(context: boundary?.context ?? "", settings: settings)
    }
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

    func logStart(seconds: Int?, denyRisky: Bool) {
        var event: Object = ["type": "start", "deny_risky": denyRisky]
        event["max_seconds"] = seconds
        event["control"] = startControl?.rawValue
        log.write("local", event)
    }

    public private(set) var stopFailure: Error?
    public private(set) var stopControl: StopControl?   // What the user stopped it with, if they did.
    public func stop(_ reason: String = "Stopped", control: StopControl? = nil, failure: Error? = nil) {
        guard stopped == nil else { return }
        stopFailure = failure
        stopControl = control
        stopped = reason
        paused = false
        if tasksEnabled && requestTasked { dropEntry() }
        endEntry(control == .quit ? .appQuit : .paused)
        if tasksEnabled {
            policy.stopped()
            gaps.stopped()
            wakeTask?.cancel()
            // Other open goals are remembered as unfinished. Nothing resumes them without the user.
            let waits = Dictionary(uniqueKeysWithValues:board.open.compactMap { item in item.watch.map { (item.id,$0.condition) } })
            for item in board.open { recordGoal(item,user:false) }
            // A goal that closed while memory was off or could not save still gets its real reason.
            for item in board.items where !item.state.isOpen {
                if let id = goalEntries[item.id]?.id { memory?.finish(id,reason:item.state == .done ? .success : .cancelled) }
            }
            for item in board.endAll(reason:reason) {
                guard let id = goalEntries[item.id]?.id else { continue }
                memory?.finish(id,reason:control == .quit ? .appQuit : .paused,
                               summary:item.progress ?? waits[item.id].map { "Was waiting for: " + $0 })
            }
        }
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
        latest = live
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
            finishCheck()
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
            endEntry(.paused)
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
            // A replacement connection is still starting and cannot be paused the usual way yet.
            // It counts as input during the gap: the new connection starts paused and nothing ends.
            if reconnecting, invalidateFrames == nil, onPause != nil, stopped == nil, let brain {
                pauseInGap()
                brain.startPaused(onlyWatching ? "" : (carried.last ?? requests.last ?? ""))
                throw InputFailure.interrupted
            }
            if let onPause, let brain, let invalidateFrames, stopped == nil {
                onlyWatching = !audio.confirming && watchOpen &&
                    ((brain.idle && brain.settled) || brain.checkingOnly)
                finishCheck()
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

    private func monitor(_ session: Session, deadline: ContinuousClock.Instant?) async {
        var next = ContinuousClock.now, nextTick = ContinuousClock.now + .seconds(1)
        while !Task.isCancelled && stopped == nil {
            if ContinuousClock.now >= nextTick { nextTick = .now + .seconds(1); tick(session) }
            if let deadline, ContinuousClock.now >= deadline { stop("Timeout"); return }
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

    // seconds is the harness's outer limit. The app passes nil and runs until Stop.
    public func start(_ request: Request, key: String, seconds: Int?, denyRisky: Bool,
                      confirm: @escaping (String) async -> Bool) async throws -> String {
        let deadline = seconds.map { ContinuousClock.now + .seconds($0) }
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

    private func run(_ request: Request, device: WaveDevice?, key: String, deadline: ContinuousClock.Instant?,
                     denyRisky: Bool, confirm: @escaping (String) async -> Bool) async throws -> String {
        // Only the app's open-ended session reconnects. A harness run ends with its connection.
        try await sustain(renew:onAnswer != nil && !denyRisky,deadline:deadline) { seed in
            try await self.attempt(request,seed:seed,device:device,key:key,deadline:deadline,denyRisky:denyRisky,confirm:confirm)
        }
    }

    private func attempt(_ request: Request, seed: [String]?, device: WaveDevice?, key: String,
                         deadline: ContinuousClock.Instant?, denyRisky: Bool,
                         confirm: @escaping (String) async -> Bool) async throws -> String {
        // A rebuilt connection may start while the user has control. It then starts paused.
        if seed != nil { absorbInput(); if let stopped { return stopped } } else { try checkInput() }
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
            if let held = guardEffect(act,approved:approved) { return held }
            let result = await bridge.run(act, ticket: ticket, confirmed: approved)
            effectFinished(result)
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
            // A harness refusal ends the session. Never reopen the mic during teardown.
            guard stopped == nil, !denyRisky else { return false }
            audio.confirming = false
            guard approved, arrival == ticket, (try? checkInput()) != nil else { return false }
            return true
        })
        enableObservation(live)
        attachTasks(live)
        live.seed = seed ?? []
        live.onExpiry = { [weak self] at in
            guard let self else { return }
            policy.connected(expiresAt:clock.now + .seconds(at - Date().timeIntervalSince1970))
        }
        live.endOnRefusal = denyRisky
        if let memory, memory.enabled {
            let tools = MemoryTools(store: memory, session: sessionID)
            live.memory = { tools.handle($0, arguments: $1) }
        }
        live.initialFrameReady = onReady != nil
        live.onAct = onAct
        live.onResumeSpeech = { [weak self] in
            guard let self, audio.input, resume(control:.voice) else { return false }
            onResumeSpeech?()
            return true
        }
        live.onVoiceReply = onVoiceReply
        attachRequests(live)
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
            if seed != nil { restore(live) }
            try await live.connect(key: key)
            let answer = try await live.run {
                if seed != nil {
                    // A rebuilt connection. The first request is not sent again.
                    // The gap ends here, once the new session has started. Until then nothing can resume.
                    self.enableTakeover(live,bridge:bridge)
                    self.reconnected()
                    if !self.paused { try self.checkInput() }
                    return
                }
                try self.checkInput()
                self.policy.up()
                switch request {
                case .text(let text):
                    self.log.write("local", ["type": "request", "text": text])
                    self.beginEntry(text)
                    self.noteRequest(text)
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

#if DEBUG
// Test-only control of the private review gate when using an offscreen
// confirmation closure in place of Loop.attempt's live WebRTC transport.
extension Loop {
    package func auditReview(_ active: Bool) { audio.confirming = active }
    // The state Loop.attempt leaves while a replacement connection starts: the old attempt's
    // defer cleared invalidateFrames, and the new attempt has set its brain before connecting.
    package func auditReplacementStarting(_ live: LiveBrain) { invalidateFrames = nil; brain = live }
}
#endif
