import AppKit
import AVFoundation
import TandemCapture
import TandemLive
import TandemCore
import TandemInput
import TandemMemory

public enum Request {
    case text(String), wav([Int16]), mic

    // Each WebRTC factory initializes and terminates its own device. Reuse
    // lets the previous factory stop the next connection's audio clock.
    package func makeDevice() -> WaveDevice? {
        if case .mic = self { return nil }
        return WaveDevice()
    }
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
    var listeningForCancel = false
    var input: Bool { !muted && (!confirming || listeningForCancel) }
    // The voice channel can speculate about retries after the local UI declined.
    // Leave input available for the next user turn. The app supplies the outcome.
    var suppressAfterDenial = false
    var output: Bool { !confirming && !suppressAfterDenial }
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
    package var onRecovery: ((String) -> Void)?
    public var onAct: (() -> Void)?
    package var editingRequest: () -> Bool = { false }
    // Keep the previous answer during background checks. A completed task
    // has a real result for the panel, even while the host still owns the turn.
    public var waitingForWatchResult: Bool { brain?.hostTurn == true && waking?.completed != true }
    public var actionPhrase: String { brain?.actionPhrase ?? "" }
    public var showText: ((String) -> Bool)?
    static let displayTool: Object = [
        "type":"function", "name":"show_text",
        "description":"When asked to print or show text on screen, display it directly in a persistent overlay while work continues. Use plain text, up to 4096 characters. No document or external message is created.",
        "parameters":["type":"object","properties":["text":["type":"string","maxLength":4096] as Object],
                      "required":["text"],"additionalProperties":false] as Object
    ]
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
    // Remember only the request numbers, for the lifetime of the existing history.
    private var cancelledSends = Set<Int>()
    package var requests: [String] { history.map(\.text) }
    public var onTitle: ((String?) -> Void)?     // The task to show in the composer.
    public var onGap: ((Bool) -> Void)?          // True while there is no connection.
    public var onNotice: ((String) -> Void)?
    // The goal being worked on now: the one the model last touched, or the one a wake is checking.
    private var currentTask: String?
    public var watchCondition: String? {
        guard tasksEnabled else { return nil }
        let open = board.open
        let item = open.first { $0.id == currentTask } ?? open.first { $0.state == .active } ?? open.first
        return item?.watch?.condition
    }
    public var title: String? {
        guard tasksEnabled else { return nil }
        let open = board.open
        return (open.first { $0.id == currentTask } ?? open.first { $0.state == .active } ?? open.first)?.goal
    }
    public var reconnecting: Bool { tasksEnabled && gaps.current }
    // The user said No to an action. It stays denied, across a reconnect too, until they ask again.
    private var pendingQuestion: ToolBridge.Review.Change?
    private var clarificationDraft: (request:Int, window:AXUIElement, message:ToolBridge.Message, shown:Bool)?
    package private(set) var denialStanding = false
    private var liveness = Liveness()
    public var openTasks: Int { tasksEnabled ? board.open.count : 0 }
    // The check now running. sent: its request has gone out.
    private var waking: (acts: Int, sent: Bool, completed: Bool)?
    // The user took the Mac while a watch was open and nothing else was going on. After the
    // quiet its checks go on. There is no request to recheck.
    package private(set) var onlyWatching = false
    private var continueAfterSwap = false
    private var restedAtLoss = false     // The same, when the connection was lost.
    private var watchOpen: Bool { tasksEnabled && board.open.contains { $0.state == .waiting } }
    private var wakeTask: Task<Void,Never>?
    private var renewing = false
    private var strandedPeers = 0        // Replaced in a row, with no answer or request between.
    private var transportLost = false
    private var lastEffect: String?
    private var effects = 0

    // The goal a reviewed action belongs to. The model named it in this request, or a check is on
    // it. With no goal named, a single goal being worked on is the one. With several and none
    // named, the action is tied to no goal: a watch or another request's goal is never blamed.
    // The model named a task with a tasks call in this user turn or this check. A check on one
    // watch names it. The task of an earlier turn, the first of several and the words of the
    // goal are never used to pick one.
    private var named = false
    private weak var tasked: LiveBrain?   // The connection whose reviews count. An older one is ignored.
    private var reviewed: (goal: String, revision: Int, turn: Int, peer: ObjectIdentifier)?
    // Counts each time the user asks: every typed submission, even of the same words, and every
    // spoken request Live hands over as new. Where a standing No is lifted, this moves. A request's
    // number in the history does not move for repeated words, so approvals are counted here.
    private var bodyEdits = RoutineSend.BodyEdits()
    private var selectedFile: String?
    private var approvalTurn = 0 {
        didSet {
            finishSubmission()
            attempted.removeAll()
            bodyEdits = RoutineSend.BodyEdits()
            selectedFile = nil
            unavailableDraft = nil
            interruptedDraft = nil
            pendingSubmission = nil
            expectedAssistantDraft = nil
            expectedEditor = nil
        }
    }
    // Local only. A different click coordinate, Return, or a replacement peer
    // must not reopen the same submission once dispatch may have happened.
    private var attempted: [ToolBridge.Message] = []
    // A status question starts a new turn but the watch is still the same
    // request. Remember the attempted update without storing the draft or AX
    // elements past the turn. The process-local fingerprint can only veto.
    private struct Update: Hashable {
        let request: Int
        let fingerprint: Int
        init(_ request: Int, _ message: ToolBridge.Message) {
            self.request = request
            var hash = Hasher()
            hash.combine(message.destination)
            hash.combine(message.payload)
            fingerprint = hash.finalize()
        }
    }
    private var updates = Set<Update>()
    private var pendingSubmission: (message: ToolBridge.Message, activations: Int, update: Update?)?
    // This also runs when the connection disappears after review, before
    // the execution closure is reached. A pointer move alone cannot send.
    private func finishSubmission() {
        guard let pending = pendingSubmission else { return }
        pendingSubmission = nil
        guard executor.activations == pending.activations else { return }
        if let update = pending.update { updates.remove(update) }
        if attempted.last == pending.message {
            attempted.removeLast()
            interruptedDraft = pending.message
        }
    }
    // Preserve evidence of an unsubmitted edit through one spoken follow-up.
    // This grants no authority. The next action needs its own instruction,
    // matching live editor, complete text and a fresh review.
    private var unreadEdit: (request:Int, task:String?, revision:Int?, text:String, editor:DesktopSafety.EditorIdentity)?
    private var expectedAssistantDraft: String?
    private var expectedEditor: DesktopSafety.EditorIdentity?
    private var newSpeech = false
    // A complete replacement can repair a failed insertion. Appending text
    // to a partial or unrelated draft cannot silently make it eligible.
    package func assistantEdit(previous: String?, expected: String, editor:DesktopSafety.EditorIdentity? = nil) {
        unreadEdit = nil
        let continues = previous.map { DesktopSafety.matchesAssistantText($0,expectedAssistantDraft) } == true && editor == expectedEditor
        expectedAssistantDraft = previous == nil || continues ? expected : ""
        expectedEditor = editor
    }
    // Keep a failed timer local to this addressed draft and request,
    // even when the model changes controls or the connection rotates.
    private var unavailableDraft: ToolBridge.Message?
    private var interruptedDraft: ToolBridge.Message?
    private var voiceCancelledDraft: ToolBridge.Message?
    // Local veto only. An old edit can arrive after another send, a status
    // question or a peer change. Retain only the recipient per request.
    private var abandoned: [Int:String] = [:]
    private var lastReviewTurn: Int?
    public private(set) var timedReview = false
    public private(set) var reviewSeconds = 5
    public private(set) var reviewPoint: CGPoint?
    package var reviewSource = "unknown"
    private var expiredReview = false
    public func reviewInputLevel() async -> Double? {
        guard timedReview, audio.listeningForCancel, audio.input else { return nil }
        return await connection?.inputLevel()
    }
    public func explicitReview() { audio.listeningForCancel = false; timedReview = false }
    public func reviewExpired() { expiredReview = true }
    package static let expiredAnswer = "The review expired before you answered. That action did not run."

    private func reviewedGoal(host: Bool) -> String? {
        let open = board.open
        if named, let id = currentTask, open.contains(where:{ $0.id == id }) { return id }
        let inPlay = goalsInPlay(host:host)
        guard inPlay.count == 1 else { return nil }
        // The only open goal is a watch that is waiting. The user's new words may have nothing
        // to do with it, so it is not tied to the action. The watch still finishes on its own.
        if !host, open.first(where:{ $0.id == inPlay[0] })?.state == .waiting { return nil }
        return inPlay[0]
    }
    // The goals an unnamed action could belong to: the watches being checked in a check, and
    // in a turn of the user's every open goal, watches included.
    private func goalsInPlay(host: Bool) -> [String] {
        let open = board.open
        if host { return board.checked.filter { id in open.contains { $0.id == id } } }
        return open.map(\.id)
    }
    private func noteRequest(_ text: String) {
        expiredReview = false
        if audio.suppressAfterDenial { audio.suppressAfterDenial = false }
        guard tasksEnabled else { return }
        if !text.isEmpty, cancelledSends.contains(requestNumber) || history.last?.spoken == true || history.last?.text != text {
            addRequest(text,spoken:false)
        }
        pendingQuestion = nil
        denialStanding = false
        approvalTurn += 1
        named = false
        strandedPeers = 0
        finishCheck()
        board.userSpoke()
    }
    private var requestWindow: AXUIElement?
    var activeWindow: () -> AXUIElement?
    private func addRequest(_ text: String, spoken: Bool) {
        if spoken { requestWindow = activeWindow() }
        if !updates.isEmpty {
            let open = Set(board.open.map(\.request))
            updates = updates.filter { open.contains($0.request) }
        }
        requestNumber += 1
        if let edit = unreadEdit, requestNumber > edit.request + 1 { unreadEdit = nil }
        if let draft = clarificationDraft, requestNumber > draft.request + 1 { clarificationDraft = nil }
        history.append((text,spoken))
        if history.count > 20 {
            let number = requestNumber - history.count + 1
            history.removeFirst()
            cancelledSends.remove(number)
            abandoned.removeValue(forKey:number)
        }
    }

    // Only one current, undeclined watch can use its own request. Later
    // instructions can withdraw a timed review, never create one.
    private var watchRequest: TaskBoard.Item? {
        guard board.checked.count == 1, let id = board.checked.first,
              let item = board.open.first(where:{ $0.id == id && $0.state == .waiting }),
              !board.isDeclined(id), board.checkRefusal() == nil,
              item.watch?.deadline.map({ $0 > clock.now }) ?? true else { return nil }
        return item
    }

    package func attachTasks(_ live: LiveBrain) {
        guard tasksEnabled else { return }
        live.rotateHistory = true
        live.appTools = ["tasks"]
        if showText != nil { live.appTools.insert("show_text") }
        live.appTool = { [weak self, weak live] name, json, user in
            guard let self else { return ["status":"failed"] }
            if name == "show_text" {
                guard let live, live === tasked, !paused, stopped == nil,
                      user || (live.hostTurn && watchRequest?.showUpdates == true),
                      let fields = try? JSONSerialization.jsonObject(with:Data(json.utf8)) as? Object,
                      let text = fields["text"] as? String, text.count <= 4096,
                      !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                      log.safe(text) == text, showText?(text) == true else {
                    return ["status":"failed","reason":"No text displayed. Requires a user request and 1–4096 characters."]
                }
                live.noteProgress()
                return ["status":"ok","displayed":true]
            }
            // A host may claim completion before attempting its first desktop action.
            if !user { expireWatches(clock.now) }
            let result = board.handle(json:json,turn:user ? .user : .hostWake,request:requestNumber,
                                      unseen:live?.changedSinceShot == true,approval:approvalTurn,words:history.last?.text ?? "")
            if result["status"] as? String == "ok", let task = result["task"] as? Object {
                live?.noteProgress()
                if user { requestTasked = true }
                named = true
                currentTask = task["id"] as? String
                if let item = board.items.first(where:{ $0.id == currentTask }) {
                    if !user && item.state == .done { waking?.completed = true }
                    recordGoal(item,user:user)
                }
            }
            onTitle?(title)
            return result
        }
        // A spoken request gets its number with its first words, before a task can be made from
        // it. Later words update that entry.
        var heard = 0
        newSpeech = false
        live.onSpokenRequest = { [weak self, weak live] turn, words in
            guard let self, let live, live === tasked else { return }
            if turn != heard { addRequest(words,spoken:true); newSpeech = true }
            else if let last = history.lastIndex(where:\.spoken) { history[last].text = words }
            heard = turn
        }
        tasked = live
        named = false   // A new connection starts with no task named.
        live.onInvalidatedReview = { [weak self, weak live] in
            guard let self, let live, live === tasked else { return }
            reviewed = nil
            if !live.hostTurn { pendingQuestion = live.pendingQuestion }
            if let goal = reviewedGoal(host:live.hostTurn), let reason = live.invalidReviewMessage {
                board.reviewedWithheld(goal,keep:false)
                board.invalidateReview(goal,reason:reason)
            }
        }
        live.onRefused = { [weak self, weak live] in
            guard let self else { return }
            guard let live, live === tasked else { return }
            denialStanding = true
            audio.suppressAfterDenial = true
            reviewed = nil
            guard let goal = reviewedGoal(host:live.hostTurn) else { return }
            board.decline(goal,turn:approvalTurn)
            board.reviewedWithheld(goal,keep:false)   // The held action has its task and its No.
        }
        // With several goals in play and none named, a risky action is not shown for review.
        // A No could not be tied to its goal, and a Yes could not release the right one.
        live.reviewGate = { [weak self, weak live] in
            guard let self else { return nil }
            guard let live, live === tasked else { return "This connection was replaced. Nothing ran." }
            guard reviewedGoal(host:live.hostTurn) == nil else { return nil }
            let inPlay = goalsInPlay(host:live.hostTurn)
            guard inPlay.count > 1 else { return nil }
            board.withhold(inPlay)
            log.write("local",["type":"review_withheld","tasks":inPlay])
            return "Not shown for review and not run: \(inPlay.joined(separator:", ")) are open and this action names none of them. Call tasks with progress for the task it belongs to, or create a task for it, then send the action again. Until then none of these tasks can be marked done."
        }
        // The goal is fixed when the user says Yes. It counts once the whole approved action ran,
        // on the same connection and in the same request.
        live.onApprovedReview = { [weak self, weak live] in
            guard let self, let live else { return }
            reviewed = nil
            guard live === tasked, let id = reviewedGoal(host:live.hostTurn),
                  let item = board.items.first(where:{ $0.id == id }) else { return }
            board.reviewedWithheld(id,keep:true)
            reviewed = (id,item.revision,approvalTurn,ObjectIdentifier(live))
        }
        live.onApprovedEffect = { [weak self, weak live] in
            guard let self, let live, live === tasked, let (goal,revision,turn,peer) = reviewed else { return }
            reviewed = nil
            if turn == approvalTurn, peer == ObjectIdentifier(live) { board.approved(goal,turn:turn,revision:revision) }
        }
        live.onNewRequest = { [weak self, weak live] in
            guard let self, let live, live === tasked else { return }
            newSpeech = false
            noteRequest("")
        }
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
        live.onRecovery = { [weak self, weak live] status in
            guard let self, let live, self.brain === live else { return }
            onRecovery?(status)
        }
        // Live emits a callback for every transcript fragment and for a
        // delayed handoff. Only the first words start a new review turn.
        live.onSpeech = { [weak self, weak live] in
            guard let self, let live, self.brain === live else { return }
            if newSpeech || !tasksEnabled {
                newSpeech = false
                noteRequest("")
            }
            onSpeech?()
        }
        guard let onAnswer else { return }
        live.onAnswer = { [weak self, weak live] reply in
            // In a request with a declined action Tandem reports what it knows: that action did not run.
            // A declined action and one held back before review are reported in the app's words.
            let answer = live?.answeredDeclined == true ? (self?.expiredReview == true ? Self.expiredAnswer : LiveBrain.declinedAnswer)
                : live?.answeredWithheld == true ? (live?.invalidReviewMessage ?? LiveBrain.withheldAnswer) : reply
            if live?.answeredWithheld == true, live?.pendingQuestion == .intent {
                self?.clarificationDraft?.shown = true
            }
            self?.strandedPeers = 0
            // A spoken request has no record yet. Give it one so it can be recalled later.
            if let self, let live, taskEntry == nil, !requestTasked, !live.hostTurn, !live.currentRequest.isEmpty {
                beginEntry(live.currentRequest)
            }
            self?.settleEntry(answer:answer,refused:live?.refusedCurrent == true || live?.answeredWithheld == true)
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
        if brain?.hostTurn == true, !approved || reviewSource == "countdown" || board.checkingSeveral {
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

    // Poll screen changes more often only during active watches. This keeps
    // the two stable samples while avoiding two seconds of idle latency.
    package var tickInterval: Duration {
        watchOpen && !paused && !onStandby ? .milliseconds(250) : .seconds(1)
    }

    // A settled screen change or a timed check that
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
        guard !editingRequest() else { return }
        var checks = board.owed(now:now)
        for item in board.due(now:now) where !checks.contains(where:{ $0.id == item.id }) { checks.append(item) }
        guard !checks.isEmpty else { return }
        board.wakeStarted(checks.map(\.id))
        currentTask = checks.first?.id
        named = checks.count == 1
        onTitle?(title)
        waking = (brain.acts,false,false)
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
        clarificationDraft = nil
        unreadEdit = nil
        if denialStanding { live.carryRefusal() }
        if let pendingQuestion { live.carryQuestion(pendingQuestion) }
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
        for index in sent.indices where cancelledSends.contains(requestNumber - history.count + index + 1) {
            sent[index].text += "\n[Mac result: the message send for this request was cancelled before dispatch. Do not retry.]"
        }
        for request in carried.reversed() {
            // Only typed requests are carried. Speech heard since then is history.
            guard let last = sent[..<end].lastIndex(where:{ !$0.spoken }), sent[last].text == request else { continue }
            sent.remove(at:last)
            end = last
        }
        return sent.map(\.text)
    }
    private func sendCarried() {
        let resume = continueAfterSwap && carried.isEmpty && !denialStanding && pendingQuestion == nil
        continueAfterSwap = false
        guard !paused, stopped == nil, resume || !carried.isEmpty, let live = latest else { return }
        let arrival = ticket
        Task { [weak self] in
            do {
                guard let self, self.latest === live, self.stopped == nil, !self.paused, self.ticket == arrival else { return }
                if resume { try live.continueWork() }
                else { try await live.sendCarried() }
            }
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
        if brain.history.due && brain.settled && busy.idle {
            log.write("local",["type":"history_renewal","items":brain.history.items,"bytes":brain.history.bytes,"image_bytes":brain.history.imageBytes])
            renewing = true
            brain.close()
            return
        }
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
        log.write("local",["type":"pause","control":"inputTap","input":firstInput ?? "unknown","during":"reconnect","held":executor.heldCount])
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
                let rollover = error is BackendHistory.Rollover
                let exhausted = BackendHistory.exhausted(error)
                guard renew, closed || retrying || rollover || exhausted else { throw error }
                if rollover || exhausted {
                    log.write("local",["type":"history_renewal","remote":exhausted,
                                       "items":latest?.history.items ?? 0,"bytes":latest?.history.bytes ?? 0,
                                       "image_bytes":latest?.history.imageBytes ?? 0])
                    if !reconnecting { continueAfterSwap = latest?.needsContinuation == true }
                }
                // A full history is a healthy transport with no space left.
                // Start its replacement immediately. A failing replacement
                // still follows the normal retry schedule.
                let planned = renewing || rollover || (exhausted && !reconnecting)
                let approvalOpen = audio.confirming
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
                if let pendingQuestion {
                    seed?.append("Waiting for a fresh instruction. Leave the draft untouched. " + pendingQuestion.message)
                }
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
        clarificationDraft = nil
        unreadEdit = nil
        do { try brain.stopTask() }
        catch { stop("Couldn’t stop the task", control: control); return false }
        log.write("local", ["type":"task_stopped", "control":control.rawValue, "posts":executor.postedCount,
                            "held":executor.heldCount])
        return true
    }

    // A typed instruction during work. The running batch is revoked first, so
    // nothing queued for the old screen can land after it.
    @discardableResult public func steer(_ request: String, origin: AXUIElement? = nil) async throws -> Bool {
        guard let brain, stopped == nil else { throw SessionIssue.unavailable }
        try checkInput()
        if !paused {
            revokeWork()
            audio.confirming = false
            try brain.yieldToTypedRequest()
            log.write("local", ["type":"steer", "posts":executor.postedCount, "held":executor.heldCount])
        }
        return try await submit(request,origin:origin)
    }

    // True once the service has the request. False if the user took over or newer words came
    // first: it has not gone out, and the note with the next turn carries it.
    @discardableResult public func submit(_ request: String, origin: AXUIElement? = nil) async throws -> Bool {
        guard let brain, stopped == nil else { throw SessionIssue.unavailable }
        try checkInput()
        log.write("local", ["type":"request","text":request])
        beginEntry(request)
        // Refresh even when an identical typed request is deduplicated in history.
        requestWindow = origin
        newSpeech = false
        noteRequest(request)
        let arrival = ticket
        do { try await brain.submit(request); return true }
        catch where stopped == nil && (paused || arrival != ticket) {
            // A replacement connection may have sent it while this one was still waiting.
            guard let now = self.brain, now !== brain else { return false }
            return !now.unsentRequests.contains(request)
        }
    }

    package var usesDesktop: Bool { executor.usesDesktop }
    private let executor: TandemInput.Executor
    private let log: any SessionLog
    let capture = Capture()
    #if DEBUG
    package func restrictCaptureToReceiver(_ pid: pid_t) { capture.receiverPID = pid }
    #endif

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
            settings.memoryBriefing = memory.briefing(includeTasks:false)
        }
        if tasksEnabled {
            settings.extraTools = [TaskBoard.tool]
            if showText != nil { settings.extraTools.append(Self.displayTool) }
        }
        return Prompt.config(context: boundary?.context ?? "", settings: settings)
    }
    private var brain: LiveBrain?
    private let boundary: (any Boundary)?
    private var stopped: String?
    private var ticket: UInt64 = 0

    public init(executor: TandemInput.Executor, log: any SessionLog, boundary: (any Boundary)? = nil,
                startControl: StartControl? = nil) {
        self.startControl = startControl
        activeWindow = { executor.usesDesktop ? DesktopSafety.activeWindow() : nil }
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
        bridge.holdDraftEdit = { [weak self, weak live] name,text,intent in
            guard let self, let live, !abandoned.isEmpty else { return false }
            let recipient = name.lowercased()
            guard abandoned.values.contains(recipient) else { return false }
            let words = (currentRequest.isEmpty ? history.last?.text ?? "" : currentRequest)
                .trimmingCharacters(in:.whitespacesAndNewlines)
            // An observation cannot select, erase or restore the abandoned draft.
            if !denialStanding, !live.hostTurn, let intent, intent.authority == .ordinary, intent.kind == .edit || intent.kind == .message,
               let body = intent.body,
               RoutineSend.addressed(intent,request:words,message:.init(destination:name,text:text ?? body),
                                     spoken:history.last?.spoken == true,
                                     sameWindow:requestWindow != nil && requestWindow == activeWindow()) {
                return false
            }
            log.write("local",["type":"cancelled_draft_held"])
            return true
        }
        invalidateFrames = { bridge.requireNewFrame() }
        live.onApprovedBatchEnd = { [weak self, weak live] in
            guard let self, live === brain else { return }
            finishSubmission()
            onApprovedBatchEnd?()
        }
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
            unreadEdit = nil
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

    private var firstInput: String?
    package func recordTakeover(_ kind: ObservedInput.Kind) {
        if !paused && firstInput == nil { firstInput = kind.rawValue }
    }
    package func yieldToEditor() {
        guard !paused, stopped == nil else { return }
        firstInput = "composer"
        executor.cancelBatch()
        try? checkInput()
    }

    func checkInput() throws {
        if let reason = executor.stopReason {
            stop(reason,control:.inputTap)
            throw InputFailure.interrupted
        }
        guard !paused else { throw InputFailure.interrupted }
        if executor.generation != ticket {
            clarificationDraft = nil
            unreadEdit = nil
            defer { firstInput = nil }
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
                log.write("local",["type":"pause","control":"inputTap","input":firstInput ?? "unknown","posts":executor.postedCount,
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
            if ContinuousClock.now >= nextTick { nextTick = .now + tickInterval; tick(session) }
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

    package func review(_ pending: String, bridge: ToolBridge, denyRisky: Bool,
                        confirm: (String) async -> Bool) async -> ToolBridge.Review {
        guard !denyRisky, (try? checkInput()) != nil else { return .declined }
        let arrival = ticket
        executor.awaitingDecision = true
        pendingSubmission = nil
        expiredReview = false
        defer { executor.awaitingDecision = false }
        var outcome: ToolBridge.Review
        var windowChanged = false
        func interrupted() -> Bool {
            stopped != nil || arrival != ticket || Task.isCancelled || (try? checkInput()) == nil
        }
        if describeConfirmation, let act = try? JSONDecoder().decode(Act.self, from: Data(pending.utf8)) {
            let checking = brain?.hostTurn == true
            let original = checking ? watchRequest : nil
            // Only use the open task for duplicate suppression. A question
            // about a watch cannot inherit that watch's permission to send.
            let goal = reviewedGoal(host:checking)
            let linked = board.open.first { $0.id == goal }
            let origin = linked?.request ?? (board.open.count == 1 ? board.open.first?.request : nil)
            let words = currentRequest.isEmpty ? (history.last?.text ?? "") : currentRequest
            let spoken = history.last?.spoken == true
            let routine = act.review != .explicit
                && tasksEnabled && brain != nil && !denialStanding
                && (!checking || original != nil)
                && !self.ledger.blocksTimedSend && self.approvalTurn > 0
            let intent = act.send
            let turn = approvalTurn
            let request = requestNumber
            let prior = clarificationDraft
            if !checking { clarificationDraft = nil }
            var candidate: ToolBridge.Message?
            var clarification: ToolBridge.Review.Change?
            var duplicate = false, unavailable = false
            let resume = !checking && spoken && unreadEdit?.request == request - 1
                && unreadEdit?.task == goal && unreadEdit?.revision == linked?.revision ? unreadEdit : nil
            let expected = expectedAssistantDraft ?? resume?.text
            let editor = expectedEditor ?? resume?.editor
            if resume == nil { unreadEdit = nil }
            outcome = await bridge.review(act,inspectMessage:true,expectedText:expected) { label,observed in
                guard arrival == self.ticket, (try? self.checkInput()) != nil else { return false }
                if let observed, observed == self.unavailableDraft {
                    unavailable = true
                    return false
                }
                let window = self.requestWindow
                let currentWindow = self.activeWindow()
                let sameWindow = !checking && window != nil && window == currentWindow
                if let observed, observed.assistant, let origin,
                   self.updates.contains(Update(origin,observed)),
                   checking || intent?.kind != .repeatSend || intent?.recipient != observed.destination
                    || !RoutineSend.mentions(observed.destination,in:words) {
                    duplicate = true
                    return false
                }
                if let observed, self.attempted.contains(where: {
                    $0.destination == observed.destination && $0.payload == observed.payload && $0.assistant == observed.assistant
                }) {
                    duplicate = true
                    return false
                }
                if let observed, observed.assistant, let expected {
                    if observed.editor != editor {
                        clarification = .conversation
                        return false
                    }
                    if let intent, intent.kind == .assistant || intent.kind == .message,
                       !RoutineSend.assistantRecipient(intent.recipient,editor:editor) {
                        clarification = .conversation
                        return false
                    }
                    if !DesktopSafety.matchesAssistantText(observed.text,expected) {
                        let diff = zip(observed.text.utf16,expected.utf16).prefix(while: { $0 == $1 }).count
                        let unit = observed.text.utf16.dropFirst(diff).first
                        let structural = unit.map { [9,10,13,32,160,8203,65279,65532].contains(Int($0)) ? Int($0) : -1 } ?? -2
                        self.log.write("local",["type":"draft_difference","expected_utf16":expected.utf16.count,
                                                "observed_utf16":observed.text.utf16.count,
                                                "prefix_utf16":diff,"structural_unit":structural])
                        clarification = editor == nil ? .draft : .differentText
                        return false
                    }
                }
                let message = observed.flatMap { draft in
                    // Legacy calls asked for a review without classifying it.
                    // Infer only from an actual, complete edit in the intended assistant.
                    let verified = draft.assistant && DesktopSafety.matchesAssistantText(draft.text,self.expectedAssistantDraft)
                    guard routine, act.review == .routine_send || verified,
                          !checking || draft.assistant else { return nil as ToolBridge.Message? }
                    if self.lastReviewTurn != turn || self.interruptedDraft == draft { return draft }
                    // A user can request several distinct updates to an assistant.
                    if draft.assistant && self.attempted.contains(where:{ $0.assistant }) && self.interruptedDraft == nil {
                        return draft
                    }
                    return nil
                }
                let inOriginalWindow = message != nil && sameWindow
                let preview = message.flatMap { draft -> String? in
                    let composed = draft.assistant && DesktopSafety.matchesAssistantText(draft.text,expected)
                    if checking {
                        guard original?.codexThrough == request, composed, intent?.authority == .ordinary, intent?.kind == .assistant,
                              intent?.recipient == draft.destination, intent?.window_only == false else { return nil }
                        return RoutineSend.codexPreview(draft)
                    }
                    if !draft.assistant && (!draft.attachments.isEmpty || self.selectedFile != nil) {
                        return RoutineSend.prepared(intent,request:words,message:draft,
                                                    sameWindow:inOriginalWindow,edited:self.bodyEdits.includes(draft.destination),
                                                    attached:self.selectedFile)
                    }
                    if inOriginalWindow, let prior, prior.shown, prior.request + 1 == request,
                       prior.window == window, prior.message == draft, !self.bodyEdits.includes(draft.destination),
                       intent?.authority == .ordinary, intent?.kind == .answer, intent?.recipient == draft.destination,
                       let body = intent?.body, RoutineSend.matches(body,draft.text,spoken:spoken) {
                        return RoutineSend.summary(destination:draft.destination,text:draft.text)
                    }
                    if draft.assistant && self.board.retainedUpdates(in:request) { return nil }
                    let instruction = resume == nil ? words : (self.history.last?.text ?? "")
                    return RoutineSend.preview(intent,request:instruction,message:draft,spoken:spoken,
                                               sameWindow:inOriginalWindow,composed:composed,resuming:resume != nil)
                }
                if observed?.assistant == true, preview == nil, act.review == .routine_send, !checking,
                   intent?.authority != .consequential, resume != nil || editor != nil ||
                   (spoken && !RoutineSend.mentions("Codex",in:self.history.last?.text ?? "")) {
                    if let message, intent?.authority == .ordinary, intent?.kind == .assistant || intent?.kind == .message,
                       intent?.window_only == true, !inOriginalWindow,
                       DesktopSafety.matchesAssistantText(message.text,expected) {
                        clarification = .originWindow
                    } else {
                        clarification = .intent
                    }
                    return false
                }
                // Sound can stop the countdown before the cancellation words
                // arrive. A delayed withdrawal cannot reopen that same draft.
                if spoken, preview == nil, let observed, let cancelled = self.voiceCancelledDraft,
                   observed.destination == cancelled.destination, observed.payload == cancelled.payload,
                   observed.attachments == cancelled.attachments, observed.assistant == cancelled.assistant {
                    self.log.write("local",["type":"cancelled_draft_held"])
                    return false
                }
                if act.review != .explicit && intent?.authority != .consequential && preview == nil {
                    let reason = !routine ? "turn" : message == nil ? "composer" :
                        window == nil ? "missing_origin" : currentWindow == nil ? "missing_focus" :
                        !inOriginalWindow ? "changed_window" : "request"
                    self.log.write("local",["type":"review_fallback","reason":reason])
                    if (spoken || intent?.authority == .conflict || intent?.authority == .unclear), !checking, let message, !message.assistant, message.attachments.isEmpty,
                       self.selectedFile == nil, RoutineSend.ordinary(message) {
                        // A missing instruction or scope is a question, never a
                        // timed-out refusal. Keep the microphone open.
                        self.abandoned[request] = message.destination.lowercased()
                        if inOriginalWindow, let window, let intent, intent.kind == .clarify,
                           RoutineSend.addressed(intent,request:words,message:message,spoken:true,sameWindow:true) {
                            self.clarificationDraft = (request,window,message,false)
                        }
                        clarification = !inOriginalWindow && intent?.window_only == true && intent?.kind != .clarify ? .scope : .intent
                        return false
                    }
                }
                let requestedSeconds = act.reviewSeconds ?? 5
                self.reviewSeconds = (5...10).contains(requestedSeconds) ? requestedSeconds : 5
                self.reviewPoint = bridge.reviewPoint(act)
                self.timedReview = preview != nil
                candidate = observed
                var reviewAudio = self.audio
                reviewAudio.listeningForCancel = self.timedReview
                reviewAudio.confirming = true
                self.audio = reviewAudio
                defer {
                    self.reviewPoint = nil
                    self.timedReview = false
                }
                // A zero interval can skip only the pause. The same target,
                // draft, activation and duplicate checks still run.
                let immediate = requestedSeconds == 0 && !checking && !spoken && !self.currentRequest.isEmpty
                    && preview != nil && RoutineSend.hasWaiver(intent,request:words)
                    && message?.attachments.isEmpty == true && self.selectedFile == nil
                    && message?.assistant == false
                    && self.interruptedDraft == nil && self.ledger.uncertainNote() == nil
                    && self.attempted.isEmpty && self.lastReviewTurn != turn
                self.lastReviewTurn = self.approvalTurn
                self.reviewSource = immediate ? "direct" : "unknown"
                let choice = immediate ? true : await confirm(preview ?? label)
                self.log.write("local",["type":"review_choice","source":self.reviewSource,"timed":self.timedReview && !immediate,"allowed":choice,"expired":self.expiredReview])
                unavailable = self.reviewSource == "unavailable"
                if unavailable && turn == self.approvalTurn { self.unavailableDraft = observed }
                if !choice, !checking, turn == self.approvalTurn, let observed, !observed.assistant,
                   ["voice","button","typed","escape","timeout"].contains(self.reviewSource) {
                    self.abandoned[request] = observed.destination.lowercased()
                }
                if !choice, preview != nil, !checking, request > 0, request == self.requestNumber,
                   ["voice","button","typed","escape"].contains(self.reviewSource) {
                    self.cancelledSends.insert(request)
                    if self.reviewSource == "voice" { self.voiceCancelledDraft = observed }
                }
                windowChanged = choice && preview != nil && inOriginalWindow && window != self.activeWindow()
                return choice
            }
            if duplicate {
                self.audio.confirming = false
                log.write("local",["type":"duplicate_held"])
                return .alreadyAttempted
            }
            if let clarification { outcome = .invalidated(clarification) }
            if unavailable { outcome = .invalidated(.countdown) }
            if resume != nil, turn == approvalTurn, candidate != nil { unreadEdit = nil }
            if turn == approvalTurn, request == requestNumber, routine, !checking, spoken, resume == nil,
               outcome == .invalidated(.unreadable) || outcome == .invalidated(.differentText),
               let expected, !expected.isEmpty, let editor, let intent,
               intent.kind == .assistant || (intent.kind == .message && intent.body == expected),
               intent.authority == .ordinary, act.review == .routine_send,
               !attempted.contains(where:{ $0.assistant && DesktopSafety.matchesAssistantText($0.text,expected) }),
               RoutineSend.assistantRecipient(intent.recipient,editor:editor),
               !intent.window_only || (requestWindow != nil && requestWindow == activeWindow()) {
                unreadEdit = (request,goal,linked?.revision,expected,editor)
            }
            if windowChanged { outcome = .invalidated(.window) }
            if outcome == .approved && interrupted() {
                outcome = .invalidated(.input)
            }
            if turn == approvalTurn {
                interruptedDraft = nil
                if let candidate, outcome == .approved {
                    attempted.append(candidate)
                    var reserved: Update?
                    if candidate.assistant {
                        let update = Update(origin ?? requestNumber,candidate)
                        if updates.insert(update).inserted { reserved = update }
                    }
                    pendingSubmission = (candidate,executor.activations,reserved)
                }
                if case .invalidated(let reason) = outcome, [.control,.focus,.draft].contains(reason) {
                    interruptedDraft = candidate
                }
            }
        } else {
            audio.confirming = true
            outcome = await confirm(pending) ? .approved : .declined
            if outcome == .approved && interrupted() { outcome = .invalidated(.input) }
        }
        var event: Object = ["type":"review_validated","allowed":outcome == .approved]
        if case .invalidated(let change) = outcome { event["reason"] = change.rawValue }
        log.write("local",event)
        if outcome == .declined { audio.suppressAfterDenial = true }
        audio.confirming = false
        audio.listeningForCancel = false
        return outcome
    }

    // seconds is the harness's outer limit. The app passes nil and runs until Stop.
    public func start(_ request: Request, key: String, seconds: Int?, denyRisky: Bool,
                      confirm: @escaping (String) async -> Bool) async throws -> String {
        let deadline = seconds.map { ContinuousClock.now + .seconds($0) }
        let microphone: Bool
        if case .mic = request { microphone = true } else { microphone = false }
        try Self.preflight(mic:microphone)
        ticket = executor.generation
        logStart(seconds:seconds,denyRisky:denyRisky)
        if case .text(let text) = request, denyRisky && LiveBrain.risky(text) {
            log.write("local", ["type": "request", "text": text])
            log.write("local", ["type": "needs_confirmation", "allowed": false])
            stop("REFUSED")
            return "REFUSED"
        }
        guard !key.isEmpty else { throw SessionIssue.credential }
        renderedBuffers = 0
        try await capture.start()
        do {
            let result = try await run(request, key: key, deadline: deadline,
                                       denyRisky: denyRisky, confirm: confirm)
            if !microphone, speakerEnabled {
                log.write("local", ["type":"audio_playout", "audible_buffers":renderedBuffers])
            }
            try await capture.stop()
            return result
        } catch {
            try? await capture.stop()
            throw error
        }
    }

    private func run(_ request: Request, key: String, deadline: ContinuousClock.Instant?,
                     denyRisky: Bool, confirm: @escaping (String) async -> Bool) async throws -> String {
        // Only the app's open-ended session reconnects. A harness run ends with its connection.
        try await sustain(renew:onAnswer != nil && !denyRisky,deadline:deadline) { seed in
            let device = request.makeDevice()
            if self.speakerEnabled { try device?.enableOutput() }
            defer { self.renderedBuffers += device?.renderedBuffers ?? 0 }
            return try await self.attempt(request,seed:seed,device:device,key:key,deadline:deadline,denyRisky:denyRisky,confirm:confirm)
        }
    }

    private func attempt(_ request: Request, seed: [String]?, device: WaveDevice?, key: String,
                         deadline: ContinuousClock.Instant?, denyRisky: Bool,
                         confirm: @escaping (String) async -> Bool) async throws -> String {
        // A rebuilt connection may start while the user has control. It then starts paused.
        if seed != nil { absorbInput(); if let stopped { return stopped } } else { try checkInput() }
        let session = try Session(model: .live, wave: device, log: log, config: configuration)
        connection = session
        if audio.muted || !audio.output { session.setAudio(input:audio.input,output:audio.output) }
        let bridge = ToolBridge(executor: executor, validate: { [weak self, boundary, beforeEvent] event in
            try beforeEvent?(event)
            try boundary?.validate(event)
            #if DEBUG
            if let self, let device, recordedStop != nil {
                sendRecording(after:executor.postedCharacters,enqueue:device.enqueue)
            }
            #endif
        })
        bridge.assistantEdit = { [weak self] previous,expected,editor in
            self?.assistantEdit(previous:previous,expected:expected,editor:editor)
        }
        // A web editor may recreate its text node after an edit. Remember
        // the edit for the whole request window, independent of node identity.
        bridge.onBodyEdit = { [weak self] window, name in
            guard let self, window == nil || window == self.requestWindow else { return }
            self.bodyEdits.record(name)
        }
        bridge.onAttachment = { [weak self] name,window in
            guard let self else { return }
            self.selectedFile = window != nil && window == self.requestWindow ? name : nil
        }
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
        }, review: { [unowned self] pending in
            await review(pending,bridge:bridge,denyRisky:denyRisky,confirm:confirm)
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
        live.onVoiceReply = { [weak self] words in
            guard let self, audio.output else { return }
            onVoiceReply?(words)
        }
        attachRequests(live)
        brain = live
        let monitor = Task { await self.monitor(session, deadline: deadline) }
        defer {
            monitor.cancel()
            live.close()
            finishSubmission()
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
    package var outputAllowed: Bool { audio.output }
    package func auditReview(_ active: Bool) { audio.confirming = active }
    // The state Loop.attempt leaves while a replacement connection starts: the old attempt's
    // defer cleared invalidateFrames, and the new attempt has set its brain before connecting.
    package func auditReplacementStarting(_ live: LiveBrain) { invalidateFrames = nil; brain = live }
}
#endif
