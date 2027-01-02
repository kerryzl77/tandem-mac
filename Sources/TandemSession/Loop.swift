import AppKit
import AVFoundation
import Carbon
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
    // The microphone stays open during a card. The model hears the user and can stop it.
    var input: Bool { !muted }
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
            // Muting stops new sound. Words already said still reach the model.
            connection?.setAudio(input:audio.input,output:audio.output)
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
    package var betweenCalls: Bool { brain?.betweenCalls == true }
    public func standby(_ enabled: Bool) { onStandby = enabled }
    public var onReady: (() -> Void)?
    public var onAnswer: ((String) -> Void)?
    public var onVoiceReply: ((String) -> Void)?
    public var onSpeechStandby: (() -> Void)?
    public var onSpeech: (() -> Void)?
    package var onRecovery: ((String) -> Void)?
    public var onAct: (() -> Void)?
    public var onActEnd: (() -> Void)?
    package var editingRequest: () -> Bool = { false }
    // Keep the previous answer during background checks. A completed task
    // has a real result for the panel, even while the host still owns the turn.
    public var waitingForWatchResult: Bool { brain?.hostTurn == true && waking?.completed != true }
    public var actionPhrase: String { brain?.actionPhrase ?? "" }
    /// Returns the cards actually visible after this command. Nil means unavailable.
    public var scratchpad: ((ScratchpadCommand) -> [ScratchpadCard]?)?
    public var showText: ((String) -> Bool)?
    public enum PinnedTextOperation: String { case status, dismiss }
    /// Return actual visibility after the operation, or nil for a detached session.
    public var pinnedText: ((PinnedTextOperation) -> Bool?)?
    private var cards = Scratchpad()
    private var legacyNote: ScratchpadCard?

    // Hosts with only the original one-note callbacks share the same tool handler.
    private func panel(_ command: ScratchpadCommand) -> [ScratchpadCard]? {
        if let scratchpad { return scratchpad(command) }
        // The single-note host can only add in its default position to an empty panel.
        if case .add(_,_,let anchor) = command {
            let empty = pinnedText.map { $0(.status) == false } ?? (legacyNote == nil)
            guard anchor == .automatic, empty else { return nil }
        }
        switch command {
        case .status: break
        case .add(let id,let text,_), .replace(let id,let text):
            guard showText?(text) == true else { return nil }
            legacyNote = .init(id:id,text:text,anchor:.automatic)
        case .dismiss, .clear:
            guard let visible = pinnedText?(.dismiss) else { return nil }
            if !visible { legacyNote = nil }
        case .move: return nil
        }
        if let pinnedText {
            guard let visible = pinnedText(.status) else { return nil }
            if !visible { return [] }
        }
        return legacyNote.map { [$0] } ?? []
    }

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
    public var clearPointers: (([CGPoint]) -> Bool)?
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
    // Everything said and done in this session, for the next connection. Never written to disk.
    package let conversation = Conversation()
    var secureInput: () -> Bool = { false }      // A password field has the keyboard.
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

    // The goal a card belongs to: the one task this request named, or the one watch that is being
    // checked. Being touched last, or being the only open goal, says nothing about the card.
    private var namedTasks = Set<String>()      // Every task this request named.
    private weak var tasked: LiveBrain?   // The connection whose reviews count. An older one is ignored.
    private var reviewed: (goal: String, revision: Int, turn: Int, peer: ObjectIdentifier)?
    // Counts each time the user asks: every typed submission, even of the same words, and every
    // spoken request Live hands over as new. Where a standing No is lifted, this moves. A request's
    // number in the history does not move for repeated words, so approvals are counted here.
    private var selectedFile: String?
    private var approvalTurn = 0 {
        didSet {
            selectedFile = nil
        }
    }
    // What went out in this session, so a card and its result can say that a message like
    // this was already posted. It is a fact for the user and the model. It holds nothing back.
    private struct Posted {
        let destination: String, payload: String, files: Set<String>
        var at: Date
        // What this Mac read on the screen, and what the model declared. Empty where unknown.
        let read: (to: String, text: String), said: (to: String, text: String)
        var effect = "", answers = 0       // Its entry in the ledger, and the answers given before its result.
        var button: Int?                   // The command whose click opened the card for its button's name.
        // Its input went out, and there is no result, no complete one, or none that the model is known to have had.
        var uncertain = true
        init(_ message: ToolBridge.Message, files: [String], at: Date,
             read: (to: String, text: String) = ("",""), said: (to: String, text: String) = ("","")) {
            self.read = (read.to.lowercased(),RoutineSend.comparisonPayload(read.text))
            self.said = (said.to.lowercased(),RoutineSend.comparisonPayload(said.text))
            destination = message.destination.lowercased()
            payload = RoutineSend.comparisonPayload(message.payload)
            self.files = Set(files.map { $0.lowercased() })
            self.at = at
        }
        func like(_ message: ToolBridge.Message, files names: [String]) -> Bool {
            let other = Self(message,files:names,at:at)
            guard payload == other.payload, files == other.files, !payload.isEmpty || !files.isEmpty else { return false }
            return destination.isEmpty || other.destination.isEmpty || destination == other.destination
        }
        // Another message for certain: the screen showed another recipient or text both times, or the model named
        // another one both times. What is unknown on one side rules nothing out.
        func differs(from other: Self) -> Bool {
            func apart(_ a: (String,String),_ b: (String,String)) -> Bool {
                if !a.0.isEmpty, !b.0.isEmpty { return a.0 != b.0 }
                return !a.1.isEmpty && !b.1.isEmpty && a.1 != b.1
            }
            return apart((read.to,said.to),(other.read.to,other.said.to)) || apart((read.text,said.text),(other.read.text,other.said.text))
                || !files.isEmpty && !other.files.isEmpty && files != other.files
        }
        private var time: String { at.formatted(date:.omitted,time:.shortened) }
        var fact: String {
            "A message like this was already posted at \(time)." + (uncertain ? " Its delivery is not confirmed, so the message may arrive twice." : "")
        }
        var doubt: String { "A send at \(time) has no confirmed delivery. If this is the same message, it may arrive twice." }
    }
    // The connection has ended. The model had the result of a send if it acted on it or answered after it.
    // Otherwise the delivery is uncertain, and what the model says later confirms nothing.
    private func doubtUnseenSends() {
        for index in posted.indices where answers == posted[index].answers {
            if ledger.entries.last(where:{ $0.callID == posted[index].effect })?.state == .finished { posted[index].uncertain = true }
        }
    }
    private var answers: Int { conversation.items.count { if case .assistant = $0 { true } else { false } } }
    private var posted = [Posted]()
    private var pendingSubmission: Posted?
    private var newSpeech = false
    public private(set) var timedReview = false
    public let reviewSeconds = 5
    public private(set) var reviewPoint: CGPoint?
    package var reviewSource = "unknown"
    private var expiredReview = false

    package func reviewShown(timed: Bool) {
        log.write("local",["type":"review_shown","timed":timed,"turn":approvalTurn])
    }
    public func explicitReview() { timedReview = false }
    public func reviewExpired() { expiredReview = true; brain?.cardExpired = true }
    package static let expiredAnswer = "Tandem's record: the card expired. The action did not run. 0 inputs were posted."
    // Tandem's own record of the cards in the current request. It stands beside what the model says
    // and never replaces it. Outcomes and counts only, so it can also go beside a claim kept in memory.
    private var cardFacts = [(text: String, ran: Bool, request: Int)]()
    private var cardEnd: (end: TaskBoard.Stopped.End, request: Int)?    // How the last card ended, and the request it was opened in. Nil if its action ran.
    private var ranBefore: Int { cardFacts.filter { $0.ran && $0.request == requestNumber }.count }
    private var workedSince = false         // The request after that one did something on the Mac itself.
    private var factsRequest = 0                    // The newest request they belong to.
    // The act on the card and its task, fixed when the act is accepted.
    private struct Card { var call: String?, goal: String?, revision: Int?, request: Int, heard: Int }     // heard: words that had arrived.
    private var card: Card?
    private var effectCard: Card?           // The approved card whose action is executing.
    private var effectCall: String?         // The call that is executing, fixed when it starts.
    private var effectAct: Act?
    private var effectHidden = false        // A password field had the keyboard when it started.
    private var effectPosts = 0             // The input events that had gone out when it started.
    private var approvedCard: (end: String, card: Card, host: Bool, turn: Int)?
    private var cardRecord: String? {
        cardFacts.isEmpty ? nil : "Tandem's record: " + cardFacts.map(\.text).joined(separator:" ")
    }
    // `end`: nil once the press of the card has run. `turn`: the one the card was opened in. A typed request
    // that began before the card was recorded is another one. Spoken words over a card are about that card.
    private func recordOutcome(_ text: String, _ end: TaskBoard.Stopped.End?, card: Card, host: Bool, turn: Int) {
        if !host, turn == approvalTurn || history.last?.spoken == true {
            cardFacts.append((text,end == nil,card.request))
            cardEnd = end.map { ($0,card.request) }
            workedSince = false
            // Words said over the card wait until it has ended. They become the next request, about this card.
            let waiting = requestNumber == card.request && (brain?.since.count ?? 0) > card.heard
            factsRequest = requestNumber + (waiting ? 1 : 0)
        }
        if let end { board.cardStopped(card.goal,end,request:card.request) }
        if let goal = card.goal { board.record(goal,text) }
        conversation.event(Conversation.record + text)
    }
    // Beside the reply, when an action of this request did not run.
    private func recordBeside(_ live: LiveBrain?) -> String? {
        guard let live, !live.hostTurn else { return nil }
        if let cardRecord { return cardFacts.allSatisfy(\.ran) ? nil : cardRecord }
        let earlier = live.answeredEarlier ?? ""
        if live.answeredDeclined { return (expiredReview ? Self.expiredAnswer : LiveBrain.declinedAnswer) + earlier }
        if live.answeredWithheld { return LiveBrain.withheldAnswer + (live.invalidReviewMessage.map { " " + $0 } ?? "") + earlier }
        return nil
    }

    // A note pinned during a check belongs to the watch it is about: the one named, or each one
    // that is checked. A watch that is done keeps its note.
    private var noteOwners: [TaskBoard.Item] {
        let checks = board.checked.compactMap { id in board.items.first { $0.id == id } }
        let named = checks.filter { namedTasks.contains($0.id) }
        return named.count == 1 ? named : checks
    }

    private var cardTask: String? {
        let mine = board.open.filter { namedTasks.contains($0.id) }
        return mine.count == 1 ? mine[0].id : nil
    }
    private func newCard(_ call: String?) -> Card {
        let goal = cardTask
        return Card(call:call,goal:goal,revision:board.items.first { $0.id == goal }?.revision,request:requestNumber,heard:brain?.since.count ?? 0)
    }
    // A transcript tail alone may still belong to an active typed
    // response. Change ownership only when Live accepts a new spoken turn.
    private var speechReplacingTyped: Int?
    // The newest event counts: a later approval, or words after a stop, end that stop's state.
    // The conversation record keeps both in order.
    private func endDenial(_ live: LiveBrain) {
        denialStanding = false
        audio.suppressAfterDenial = false
        live.endRefusal()
    }
    private func noteSpokenRequest() {
        if taskEntry != nil {
            endEntry(.paused)
            speechReplacingTyped = requestNumber
        }
        newSpeech = false
        noteRequest("")
    }
    private func noteRequest(_ text: String) {
        expiredReview = false
        // Spoken words can be announced again when they are handed over. What a card did under them stays.
        if !text.isEmpty || factsRequest < requestNumber { cardFacts = []; cardEnd = nil }
        if audio.suppressAfterDenial { audio.suppressAfterDenial = false }
        guard tasksEnabled else { return }
        if !text.isEmpty, cancelledSends.contains(requestNumber) || history.last?.spoken == true || history.last?.text != text {
            addRequest(text,spoken:false)
        }
        conversation.user(text)
        denialStanding = false
        approvalTurn += 1
        namedTasks = []
        strandedPeers = 0
        finishCheck(userArrived:true)
        board.userSpoke()
    }
    private var requestWindow: AXUIElement?
    var activeWindow: () -> AXUIElement?
    private func addRequest(_ text: String, spoken: Bool) {
        if spoken {
            // Spoken requests get a memory entry only when answered. Release
            // the preceding request's board marker at the first words instead.
            clearBoardRequest()
            requestWindow = activeWindow()
        }
        requestNumber += 1
        history.append((text,spoken))
        if history.count > 20 {
            let number = requestNumber - history.count + 1
            history.removeFirst()
            cancelledSends.remove(number)
        }
    }


    package func attachTasks(_ live: LiveBrain) {
        guard tasksEnabled else { return }
        live.rotateHistory = true
        live.conversation = conversation
        live.appTools = ["tasks"]
        if scratchpad != nil || showText != nil { live.appTools.insert("show_text") }
        if scratchpad != nil || pinnedText != nil {
            live.appTools.insert("pinned_text")
            live.pinnedCards = { [weak self, weak live] in
                guard let self, let live, live === tasked, stopped == nil else { return nil }
                return panel(.status)?.map(\.descriptor)
            }
            live.pinnedTextOpen = { [weak live] in live?.pinnedCards?().map { !$0.isEmpty } }
        }
        live.appTool = { [weak self, weak live] name, json, user in
            guard let self else { return ["status":"failed"] }
            if name == "pinned_text" || name == "show_text" {
                guard let live, live === tasked, !paused, stopped == nil else {
                    return ["status":"failed","reason":"The user has taken over or the session has ended."]
                }
                // A watch may pin and update a note of its own. The user's cards are changed in the user's turn.
                guard user || name == "show_text" else {
                    return ["status":"failed","reason":"The app started this turn. pinned_text works in a turn the user started."]
                }
                return cards.handle(name,json,watches:user ? nil : noteOwners,panel:panel,safe:log.safe)
            }
            // A host may claim completion before attempting its first desktop action.
            if !user { expireWatches(clock.now) }
            let result = board.handle(json:json,turn:user ? .user : .hostWake,request:requestNumber,
                                      unseen:live?.changedSinceShot == true)
            if result["status"] as? String == "ok", let task = result["task"] as? Object {
                if user { requestTasked = true }
                currentTask = task["id"] as? String
                if let currentTask { namedTasks.insert(currentTask) }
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
            conversation.heard(words,new:turn != heard)
            if turn != heard { addRequest(words,spoken:true); newSpeech = true }
            else if let last = history.lastIndex(where:\.spoken) { history[last].text = words }
            heard = turn
        }
        tasked = live
        live.onCard = { [weak self, weak live] call in
            guard let self, let live, live === tasked else { return }
            card = newCard(call)
        }
        live.onInvalidatedReview = { [weak self, weak live] in
            guard let self, let live, live === tasked else { return }
            reviewed = nil
            let ended = card ?? newCard(nil), goal = ended.goal
            card = nil
            board.cardStopped(goal,.stopped,request:ended.request)
            if let goal, let reason = live.invalidReviewMessage {
                board.invalidateReview(goal,reason:reason)
            }
        }
        live.onRefused = { [weak self, weak live] in
            guard let self else { return }
            guard let live, live === tasked else { return }
            denialStanding = true
            audio.suppressAfterDenial = true
            reviewed = nil
            let ended = card ?? newCard(nil), goal = ended.goal
            card = nil
            board.cardStopped(goal,expiredReview ? .expired : .stopped,request:ended.request)
            guard let goal else { return }
            board.decline(goal,turn:approvalTurn,expired:expiredReview)
        }
        // The goal is fixed when the user says Yes. It counts once the whole approved action ran,
        // on the same connection and in the same request.
        live.onApprovedReview = { [weak self, weak live] in
            guard let self, let live, live === tasked else { return }
            endDenial(live)
            reviewed = nil
            if card == nil { card = newCard(nil) }
            guard let id = card?.goal ?? board.onlyGoal, let item = board.items.first(where:{ $0.id == id }) else { return }
            reviewed = (id,item.revision,approvalTurn,ObjectIdentifier(live))
        }
        live.onApprovedEffect = { [weak self, weak live] in
            guard let self, let live, live === tasked else { return }
            // Already recorded where the action ran, unless no executor of this Mac was involved.
            if let card { noteApprovedRun(card) }
            guard let (goal,revision,turn,peer) = reviewed else { return }
            reviewed = nil
            if turn == approvalTurn, peer == ObjectIdentifier(live) { board.approved(goal,turn:turn,revision:revision) }
        }
        live.onNewRequest = { [weak self, weak live] in
            guard let self, let live, live === tasked else { return }
            noteSpokenRequest()
        }
        // Results queued on this connection with no sign yet that the service has them.
        var unproven = [(effect: String, after: Int)]()
        live.onResultSent = { [weak self] create in
            if let id = self?.lastEffect { unproven.append((id,create)) }
        }
        let epoch = ledger.epoch
        live.onDelivered = { [weak self] create in
            self?.ledger.noteReceived(epoch:epoch)
            for item in unproven where item.after < create { self?.ledger.delivered(callID:item.effect) }
            unproven.removeAll { $0.after < create }
        }
    }

    // What the user says and what the model answers.
    package func attachRequests(_ live: LiveBrain) {
        if let memory, memory.enabled {
            let tools = MemoryTools(store: memory, session: sessionID)
            // A typed request is saved before recall. Read its ID at call time,
            // since a connection can serve several requests and ongoing goals.
            live.memory = { [weak self] in tools.handle($0, arguments: $1, excludingTask: self?.taskEntry, record: self?.cardRecord) }
        }
        live.onRecovery = { [weak self, weak live] status in
            guard let self, let live, self.brain === live else { return }
            onRecovery?(status)
        }
        // Live emits a callback for every transcript fragment and for a
        // delayed handoff. Only the first words start a new review turn.
        live.onSpeech = { [weak self, weak live] in
            guard let self, let live, self.brain === live else { return }
            if newSpeech || !tasksEnabled {
                noteSpokenRequest()
            } else { endDenial(live) }
            onSpeech?()
        }
        guard let onAnswer else { return }
        live.onAnswer = { [weak self, weak live] reply in
            // The model's own words reach the user, the history and memory. What this Mac knows about an
            // action that did not run stands beside them, so a wrong claim is visibly contradicted.
            let record = self?.recordBeside(live)
            let answer = [reply,record].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator:"\n")
            self?.strandedPeers = 0
            // A spoken request has no record yet. Give it one so it can be recalled later.
            if let self, let live, taskEntry == nil, !requestTasked, !live.hostTurn, !live.currentRequest.isEmpty {
                // Preserve the answer in the session, but never invent a
                // completed task from a reply with two possible owners.
                if live.ambiguousHandoffAnswer {
                    log.write("local",["type":"ambiguous_memory_skipped"])
                } else {
                    // After a tool, the desktop context may still contain
                    // the typed request. Use the new turn's own words.
                    let replacement = speechReplacingTyped == requestNumber ? history.last?.text : nil
                    beginEntry(replacement ?? live.currentRequest)
                }
            }
            // A request that is asked about once more keeps its entry open for that reply.
            if live?.reminding != true { self?.settleEntry(answer:reply,refused:live?.refusedCurrent == true || live?.answeredWithheld == true) }
            if let self { factsRequest = min(factsRequest,requestNumber) }
            self?.onTitle?(self?.title)
            self?.log.write("local", ["type":"answer","text":answer])
            self?.conversation.assistant(reply)
            if let record { self?.conversation.event(record) }
            onAnswer(answer)
        }
    }

    // Records a batch just before it reaches the Mac. It returns nil: nothing here refuses one.
    @discardableResult package func guardEffect(_ act: Act, approved: Bool) -> BatchResult? {
        effectCall = brain?.executingCall
        let goesOn = approved && effectCall != nil && ranFirst?.call == effectCall && lastEffect != nil
        if !goesOn {
            effects += 1
            lastEffect = "e\(effects)"
        }
        effectAct = act
        effectCard = approved ? card : nil
        effectHidden = secureInput()
        effectPosts = executor.postedCount
        conversation.started(effectCall,hidden:effectHidden)
        if goesOn { ledger.resume(callID:lastEffect!) }
        else { ledger.begin(callID:lastEffect!,act:act,task:title,needsApproval:approved,hidden:effectHidden) }
        // Recorded before the press, so a lost connection cannot lose it.
        if !approved { pendingSubmission = nil }
        if var sent = pendingSubmission {
            sent.effect = lastEffect!
            posted.append(sent)
            if posted.count > 64 { posted.removeFirst() }
        }
        return nil
    }
    // The text of the call follows here, once it is known that no password field had the keyboard.
    private func logExecution(_ result: BatchResult, hidden: Bool) {
        guard let act = effectAct else { return }
        effectAct = nil
        var row: Object = ["type":"execution","frame_id":act.frame_id,"statuses":result.results.map(\.status)]
        row["call_id"] = effectCall
        if !hidden {
            let typed = act.commands.compactMap { if case .type(let text)? = $0 { text } else { nil } }
            if !typed.isEmpty { row["typed"] = typed }
            row["send_body"] = act.send?.body
        }
        log.write("local",row)
    }
    package func effectFinished(_ result: BatchResult) {
        let hidden = effectHidden || secureInput() || result.note?.contains(InputFailure.protectedField.description) == true
        let done = result.results.prefix { $0 == .ok }.count, count = result.results.count
        let act = effectAct, pressed = result.pressRan, slept = executor.sleptBeforePress
        if let cardEnd, requestNumber > cardEnd.request, let act,
           zip(act.commands,result.results).contains(where:{ command,row in
               if case .wait? = command { return false }
               return row == .ok
           }) { workedSince = true }
        let end: TaskBoard.Stopped.End? = pressed ? nil : result.skippedWithoutInput || slept ? .notRun : .cutOff
        // Recorded for the task of its own card, also when the connection was replaced meanwhile.
        if let ran = effectCard {
            effectCard = nil
            if end == nil { noteApprovedRun(ran) }
            else if let end { board.cardStopped(ran.goal,end,request:ran.request) }
        }
        let before = unrun(result.ranBefore)
        ranFirst = done > 0 && result.results.contains(.confirm) ? (effectCall,done) : nil
        logExecution(result,hidden:hidden || effectCall == nil)
        conversation.ran(effectCall,result.results.map(\.status),posted:result.posted_characters,hidden:hidden)
        if executor.postedCount == effectPosts, (result.posted_characters ?? 0) == 0,
           result.results.allSatisfy({ $0 == .stale || $0 == .skipped || $0 == .invalid }) { conversation.didNothing(effectCall) }
        if let id = lastEffect { ledger.finish(callID:id,result:result,hidden:hidden) }
        if let card = approvedCard {
            approvedCard = nil
            let ran = end != .notRun
            recordOutcome("a card was shown and \(card.end). " + (slept
                ? "The Mac went to sleep before the press. The press did not run, \(result.posted_characters ?? 0) characters posted."
                : result.clickOnly ? "The click ran. The Return behind it did not run. No send is recorded."
                : ran
                ? (done == count ? "The action ran: " : pressed ? "The press ran and the commands after it did not: " : "The action ended early and its outcome is unknown: ") + "\(done) of \(count) command\(count == 1 ? "" : "s") succeeded" + (result.posted_characters.map { $0 > 0 ? ", \($0) characters posted" : "" } ?? "") + "."
                : before),end,card:card.card,host:card.host,turn:card.turn)
        }
        // Without a press nothing was sent, whatever ran before it.
        if pendingSubmission != nil {
            if slept || result.press == nil { posted.removeLast() }
            else if pressed, let index = posted.indices.last {
                // With another press left out behind it, only a button known to send makes this one the send.
                let unsure = act.flatMap(result.leftOut) != nil && posted[index].button != result.press
                posted[index].uncertain = unsure || ledger.entries.last { $0.callID == lastEffect }?.state == .uncertain
                posted[index].answers = answers
            }
        }
        pendingSubmission = nil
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
    private func finishCheck(userArrived: Bool = false) {
        guard let check = waking else { return }
        waking = nil
        // The board tracks task progress per watch. Repeating wait is not progress.
        board.wakeEnded(progressed:brain.map { $0.acts > check.acts } ?? false,
                        cutOff:!check.sent || brain?.idle != true,preempted:userArrived && !check.sent)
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
        guard !reconnecting, brain.canWake else { return }
        finishCheck()
        expireWatches(now)
        guard !editingRequest() else { return }
        var checks = board.owed(now:now)
        for item in board.due(now:now) where !checks.contains(where:{ $0.id == item.id }) { checks.append(item) }
        guard !checks.isEmpty else { return }
        board.wakeStarted(checks.map(\.id))
        currentTask = checks.first?.id
        namedTasks = checks.count == 1 ? [checks[0].id] : []
        onTitle?(title)
        waking = (brain.acts,false,false)
        log.write("local",["type":"watch_wake","tasks":checks.map(\.id)])
        do {
            let revisions = Dictionary(uniqueKeysWithValues:checks.map { ($0.id,$0.revision) })
            if try await brain.wake(board.wakeNote(for:checks),revisions:revisions) {
                waking?.sent = true
                conversation.event("The app started a check of watched tasks: " + checks.map(\.id).joined(separator:", ") + ".")
            }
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
        // A quiet reassessment after takeover still belongs to the same
        // request, even if a network loss replaced its connection. Carry
        // accounting separately from permission to resume automatically.
        if continueAfterSwap || (paused && !onlyWatching), carried.isEmpty, let latest {
            live.inheritCallBudget(from:latest)
        }
        if paused { live.startPaused(onlyWatching ? "" : (carried.last ?? requests.last ?? ""),open:openAtLoss) }
        if let latest { live.inheritReviewed(from:latest); live.inheritRequest(from:latest) }
        if openAtLoss, carried.isEmpty, let latest { live.inheritResent(from:latest) }
        latest = live
    }
    // The newest connection's brain, kept through a gap for the requests it never sent.
    private var latest: LiveBrain?
    private var carried = [String]()
    private var pendingSpeech = ""
    private var openAtLoss = false      // The newest request had no answer when the connection ended.
    private func sendCarried() {
        if !pendingSpeech.isEmpty {
            defer { pendingSpeech = "" }
            // Muting or a touch during the gap takes back nothing that was said.
            if stopped == nil, carried.isEmpty {
                latest?.restoreSpeech(pendingSpeech)
                continueAfterSwap = false
                return
            }
        }
        let resume = continueAfterSwap && carried.isEmpty && !denialStanding
        continueAfterSwap = false
        guard !paused, stopped == nil, resume || !carried.isEmpty, let live = latest else { return }
        if resume {
            live.stillOwed()     // Also if this connection ends before the question goes out.
            // At once, so that a watch check already queued finds the request open.
            do { try live.continueWork() }
            catch { if brain === live { stop("Couldn’t submit the request",failure:error) } }
            return
        }
        let arrival = ticket
        Task { [weak self] in
            do {
                guard let self, self.latest === live, self.stopped == nil, !self.paused, self.ticket == arrival else { return }
                try await live.sendCarried()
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
                }
                // A request without its answer goes on with one question to the model, however the
                // connection ended. Nothing is replayed.
                if !reconnecting { continueAfterSwap = latest?.needsContinuation == true; openAtLoss = latest?.requestOpen == true }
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
                if !reconnecting { pendingSpeech = latest?.unservedSpeech ?? "" }
                finishCheck()
                if touched { pauseInGap() } else if !paused { ticket = executor.generation }
                doubtUnseenSends()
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
                let state = paused ? ["The user is using the Mac. A fresh screenshot follows when their hands are still."] : []
                let told = conversation.lines(unsent:carried,secure:secureInput())
                seed = Seed.build(SeedInput(openTasks:board.open.isEmpty ? "" : board.seed(limitCharacters:.max),
                                            conversation:told,
                                            uncertain:ledger.uncertainNote(secure:secureInput()),cardWasOpen:approvalOpen,
                                            outcome:told.last(where:\.request).map { conversation.outcomeInShort(of:$0.text,open:openAtLoss) } ?? "",state:state))
                conversation.event("The service connection ended and was replaced.")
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
    // The one memory entry of each goal on the task list. It is on
    // disk while the goal is open, so a crash leaves it for closeAbandoned. Entries are only ever
    // written from here, never read back into the list. An id stays here after the user forgets the
    // entry, so later changes find nothing to update and never write it again.
    private var goalEntries = [String:String]()
    // The press of an approved action ran. Goals closed before it on the assistant's word keep that word,
    // and their record says that an action ran afterwards.
    private func noteApprovedRun(_ ran: Card) {
        card = nil
        for id in board.approvedRan(ran.goal,revision:ran.revision,request:ran.request) {
            if let entry = goalEntries[id], let fact = board.unconfirmed(id) { memory?.update(entry,record:fact) }
        }
        // An open goal has a run now, so the record of an earlier card no longer stands beside its progress.
        for item in board.open where goalEntries[item.id] != nil { recordGoal(item,user:false) }
    }
    private func recordGoal(_ item: TaskBoard.Item, user: Bool) {
        if goalEntries[item.id] != nil {
            if user && item.state.isOpen { dropEntry() }   // The request was about a goal that has its own entry.
        } else if user, let id = taskEntry {
            taskEntry = nil   // The request became this goal. Its entry carries on.
            goalEntries[item.id] = id
        } else if item.state != .cancelled, let id = memory?.begin(item.goal,session:sessionID) {
            goalEntries[item.id] = id
        }
        guard let entry = goalEntries[item.id] else { return }   // Off, refused or not saved. The next change tries again.
        do {
            try memory?.track(entry,goal:item.goal,sendTo:item.sendTo,progress:item.progress ?? item.earlierProgress,
                      beforeChange:item.progress == nil,
                      condition:(item.watch ?? item.earlierWatch)?.condition,
                      remaining:(item.watch ?? item.earlierWatch)?.deadline.map { ($0 - clock.now) / .seconds(1) },
                      watchBeforeChange:item.shownEarlierWatch != nil,record:board.unconfirmed(item.id))
        } catch MemoryError.sensitive {
            // The new goal cannot be kept, and the old words no longer describe it.
            if let memory, (try? memory.forget(entry)) != nil { goalEntries[item.id] = nil }
            return
        } catch {}   // Off, forgotten or not saved. The session goes on.
        // Only a task the model marked done, with its checked result, is remembered as finished.
        if item.state == .done { memory?.finish(entry,reason:.success,summary:item.result,unverified:board.unconfirmed(item.id)) }
        if item.state == .cancelled { memory?.finish(entry,reason:.cancelled) }
    }
    // What memory keeps when the model answers. An answer is not always a finished task:
    // a request can be waiting on a watch, or declined.
    // After a card that did not run, the answer is the assistant's report and no more.
    package func settleEntry(answer: String, refused: Bool) {
        if tasksEnabled && requestTasked { dropEntry() }   // The task list records each goal on its own.
        // Words said over a card are a request of their own. One that did nothing on the Mac can only report about
        // that card, so its answer is not confirmed. One that did keeps its own end, with the fact beside it.
        else if refused || cardEnd != nil && !(workedSince && cardEnd?.request != requestNumber) {
            endEntry(.paused,summary:answer,unverified:TaskBoard.Stopped(cardEnd?.end ?? (expiredReview ? .expired : .stopped)).fact(.init(own:ranBefore)))
        }
        else if cardEnd != nil, let cardRecord { endEntry(.success,summary:answer + " " + cardRecord) }
        else { endEntry(.success,summary:answer) }
    }
    private func clearBoardRequest() {
        if tasksEnabled && requestTasked { dropEntry() }
        requestTasked = false
    }
    private func beginEntry(_ request: String) {
        clearBoardRequest()
        endEntry(.paused)
        guard !request.isEmpty else { return }
        taskEntry = memory?.begin(request, session: sessionID)
    }
    private func endEntry(_ reason: TaskEntry.Reason, summary: String? = nil, unverified: String? = nil) {
        guard let id = taskEntry else { return }
        taskEntry = nil
        memory?.finish(id, reason: reason, summary: summary, unverified: unverified)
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
    // MARK: Confined rehearsal. Every member below can only withhold an image or an action.
    package func confine(_ confinement: Confinement) {
        capture.confinement = confinement
        executor.confine(confinement)
        log.write("local",confinement.summary)
    }
    // Stop before the bridge reads controls or text in an app outside the rehearsal. An approved
    // act goes on to the bridge, which owns that approval and refuses a changed front app itself.
    func confinedRefusal(_ act: Act, approved: Bool) -> BatchResult? {
        guard let refusal = executor.confinement?.blocked(act.commands,approved:approved) else { return nil }
        log.write("local",["type":"confined_refusal","reason":refusal.description])
        return BatchResult([.failed] + Array(repeating:.skipped,count:max(0,act.commands.count - 1)),note:refusal.description)
    }
    /// Set only for a confined rehearsal: one metered connection, and a microphone only if its list asks for voice.
    package var meter: RehearsalMeter?
    /// Without the synthetic device WebRTC opens the real microphone.
    package func checkMicrophone(_ device: WaveDevice?) throws {
        guard device != nil || meter?.voice != false else { throw SessionIssue.microphonePermission }
    }
    package var renews: Bool { onAnswer != nil && meter == nil }
    #else
    private var renews: Bool { onAnswer != nil }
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
            try await capture.catchUp()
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
    // A picture from before the Mac slept is out of date, like one from before Tandem's own input.
    package func macIsAwake() { capture.inputEnded() }
    // The capture side of a connection.
    func attachCapture(_ live: LiveBrain) {
        live.afterAction = { [weak self] in
            guard let self else { throw CancellationError() }
            return try await settled(ordinary:true)
        }
        live.catchUp = { [weak self] in try await self?.capture.catchUp() }
        live.missingPicture = { [weak self] in self?.capture.missing($0) }
    }
    func settled(ordinary: Bool) async throws -> Bool {
        let arrival = ticket
        let stable = if ordinary { try await capture.afterAction(region:boundary?.region) }
                     else { try await capture.settle(region:boundary?.region) }
        try checkInput()
        guard arrival == ticket else { throw InputFailure.interrupted }
        try await refreshAfterTakeover()
        if !ordinary { try await capture.catchUp() }
        try checkInput()
        guard arrival == ticket else { throw InputFailure.interrupted }
        return stable
    }
    func picture(_ bridge: ToolBridge) throws -> LiveBrain.Snapshot {
        let (record, jpeg, hash) = try capture.shot(bridge: bridge, region: boundary?.region)
        remember(record.id, capture.reference)
        try onScreenshot?(record.id, jpeg)
        let m = record.mapping
        return (Frame(id: record.id, bounds: CGRect(x: m.display.x, y: m.display.y,
                width: m.display.widthPt, height: m.display.heightPt), width: m.shotW, height: m.shotH, note: capture.note), jpeg, hash)
    }
    func run(_ act: Act, approved: Bool, bridge: ToolBridge) async -> BatchResult {
        guardEffect(act,approved:approved)
        let posts = executor.postedCount
        let result = await bridge.run(act, ticket: ticket, confirmed: approved)
        let opened = zip(act.commands,result.results).contains { command, row in
            if case .openApp? = command { return row == .ok }
            return false
        }
        if opened || executor.postedCount != posts { capture.inputEnded() }
        effectFinished(result)
        return result
    }
    func enableObservation(_ live: LiveBrain) {
        guard settings.observeChange else { return }
        // A connection's own timers are cancelled at its end and can still finish one step after it.
        // They end as cancelled if the session is gone by then, and keep it until they return if it is not.
        live.observe = { [weak self] in
            guard let self else { throw CancellationError() }
            return try await observe($0,prior:$1)
        }
    }
    var configuration: Object {
        var settings = settings
        if let memory, memory.enabled {
            // A failed refresh must not reintroduce a previously cached note.
            settings.memory = true
            settings.memoryBriefing = (try? memory.refreshForReading()) == nil ? nil : memory.briefing(includeTasks:false)
        }
        if tasksEnabled {
            settings.extraTools = [TaskBoard.tool]
            if scratchpad != nil || showText != nil { settings.extraTools.append(Scratchpad.showTool) }
            if scratchpad != nil || pinnedText != nil { settings.extraTools.append(Scratchpad.controlTool) }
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
            for item in board.open { recordGoal(item,user:false) }
            // A goal that closed while memory was off or could not save still gets its real reason.
            for item in board.items where !item.state.isOpen {
                if let id = goalEntries[item.id] {
                    let fact = item.state == .done ? board.unconfirmed(item.id) : nil
                    memory?.finish(id,reason:item.state == .done ? .success : .cancelled,summary:fact == nil ? nil : item.result,unverified:fact)
                }
            }
            for item in board.endAll(reason:reason) {
                guard let id = goalEntries[item.id] else { continue }
                memory?.finish(id,reason:control == .quit ? .appQuit : .paused)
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
        live.onApprovedBatchEnd = { [weak self, weak live] in
            self?.dropApprovedCard()
            guard let self, live === brain else { return }
            onApprovedBatchEnd?()
        }
        live.postingCounts = { [weak self] in (self?.executor.postedCharacters ?? 0,self?.executor.postedCount ?? 0) }
        live.interruptedText = { [weak self] in self?.executor.interruptedText ?? "" }
        live.onResponseActivity = { [weak self] active in
            guard let self, stopped == nil, responseInFlight != active else { return }
            responseInFlight = active
            onResponseActivity?(active)
        }
        // The model called stop. Its request goes on, so only the input and the card end.
        live.onModelStop = { [weak self] in
            guard let self, stopped == nil else { return }
            revokeWork()
            stoppedByModel = asking != nil
            asking?.cancel()
            log.write("local",["type":"model_stop","card":asking != nil,"posts":executor.postedCount,"held":executor.heldCount])
            if !paused { onRequestStop?() }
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

    private var asking: Task<Bool,Never>?      // The open card.
    private var stoppedByModel = false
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
                        confirm: @escaping (String) async -> Bool) async -> ToolBridge.Review {
        guard !denyRisky, (try? checkInput()) != nil else { return .declined }
        let arrival = ticket
        executor.awaitingDecision = true
        pendingSubmission = nil
        expiredReview = false
        defer { executor.awaitingDecision = false }
        var outcome: ToolBridge.Review
        func interrupted() -> Bool {
            stopped != nil || arrival != ticket || Task.isCancelled || (try? checkInput()) == nil
        }
        if describeConfirmation, let act = try? JSONDecoder().decode(Act.self, from: Data(pending.utf8)) {
            let checking = brain?.hostTurn == true
            let intent = act.send
            let turn = approvalTurn, request = requestNumber
            var candidate: Posted?
            var refusal: ToolBridge.Review.Change?
            var submission = false, shown = false
            brain?.reviewFact = nil
            outcome = await bridge.review(act,inspectMessage:true) { label,observed in
                guard arrival == self.ticket, (try? self.checkInput()) != nil else { return false }
                // macOS asks for the user's own hand here. A malformed call names no action.
                guard !bridge.reviewSecurityApproval, act.review != .invalid else {
                    refusal = .authority
                    self.log.write("local",["type":"timer_refused","security":bridge.reviewSecurityApproval,"invalid":act.review == .invalid])
                    return false
                }
                // An action the model declares a payment or a deletion needs a Yes. Everything else counts down.
                let timed = act.review != .explicit
                // An outward press with a message declared beside it shows that message, whatever its kind is called.
                submission = bridge.isSubmission(act) || (timed && act.effect == .external && intent != nil && act.isSingleActivation)
                // One act can also click into the field, type and send. A press that has its card for the button's name
                // counts like a declared one.
                let presses = act.commands.contains { switch $0 { case .click?, .key?: true; default: false } }
                let button = bridge.sendingButton
                // So does a Return behind the text or the click into its field, in an act the model called external. A
                // search is none of that, and a click that was the press itself leaves no Return.
                let written = act.commands.drop { switch $0 { case .type?, .click?: false; default: true } }
                    .contains { if case .key(let keys)? = $0 { ["return","enter"].contains(keys.last) } else { false } }
                let sends = submission || timed && presses && (act.declaresSubmission || button != nil
                    || act.effect == .external && (intent != nil || written))
                var details = label
                if sends {
                    // The card shows what this Mac reads. The proposal fills in what it cannot read.
                    let files = observed?.attachments ?? bridge.reviewFiles
                    let read = bridge.reviewShownRecipient ?? bridge.reviewObservedRecipient
                        ?? observed.flatMap { RoutineSend.conflicts($0,with:intent?.recipient ?? "") ? $0.destination : nil }
                    let proposed = intent.flatMap { $0.recipient.isEmpty ? nil : $0.recipient }
                    let message = ToolBridge.Message(destination:read ?? proposed ?? observed?.destination ?? "",
                        text:observed?.text ?? intent?.body ?? "",assistant:observed?.assistant ?? (intent?.kind == .assistant),
                        editor:observed?.editor,attachments:files.isEmpty ? self.selectedFile.map { [$0] } ?? [] : files)
                    var sending = Posted(message,files:bridge.reviewFileNames,at:Date(),
                        read:(read ?? observed.flatMap { $0.destinationReliable ? $0.destination : nil } ?? "",observed?.text ?? ""),
                        said:(intent?.recipient ?? "",intent?.body ?? ""))
                    sending.button = button
                    // A button that deletes or pays sends no message, unless the model declared one.
                    let counts = intent != nil || !bridge.reviewDeletesOrPays
                    if counts { candidate = sending }
                    if submission {
                        details = RoutineSend.summary(destination:message.destination,text:message.text,control:label,
                                                      field:bridge.reviewFieldLabel,files:message.attachments)
                    }
                    // Both can be true: one send of this message is confirmed, and another that could be the same is not.
                    // The newest send of this message speaks for the earlier ones to the same recipient.
                    let like = counts ? self.posted.last { $0.like(message,files:bridge.reviewFileNames) } : nil
                    let unsure = !counts || like?.uncertain == true ? nil : self.posted.last {
                        $0.uncertain && !$0.differs(from:sending)
                            && !($0.like(message,files:bridge.reviewFileNames) && $0.destination == like?.destination)
                    }
                    let warning = [unsure?.doubt,like?.fact].compactMap { $0 }.joined(separator:"\n")
                    if !warning.isEmpty { details = warning + "\n" + details }
                    if submission || !warning.isEmpty { self.brain?.reviewFact = submission ? details : warning }
                }
                self.reviewPoint = bridge.reviewPoint(act)
                self.timedReview = timed
                self.audio.confirming = true
                defer {
                    self.reviewPoint = nil
                    self.timedReview = false
                }
                self.reviewSource = "unknown"
                shown = true
                let card = act.effect.map { "Expected effect · " + $0.claim + "\n" + details } ?? details
                self.stoppedByModel = false
                let asking = Task { @MainActor in await confirm(card) }
                self.asking = asking
                var choice = await withTaskCancellationHandler { await asking.value } onCancel: { asking.cancel() }
                self.asking = nil
                if self.stoppedByModel {
                    self.reviewSource = "model"
                    choice = false
                } else if self.executor.reviewEscapePressed {
                    self.reviewSource = "escape"
                    choice = false
                }
                self.log.write("local",["type":"review_choice","source":self.reviewSource,"timed":self.timedReview,"allowed":choice,"expired":self.expiredReview])
                if ["unavailable","interrupted"].contains(self.reviewSource) { refusal = .countdown }
                if !choice {
                    if submission, !checking, request == self.requestNumber,
                       ["voice","button","typed","escape"].contains(self.reviewSource) { self.cancelledSends.insert(request) }
                }
                return choice
            }
            // Escape can land after countdown expiry during target recheck.
            if shown && executor.reviewEscapePressed {
                reviewSource = "escape"
                if submission, !checking, request == requestNumber { cancelledSends.insert(request) }
                log.write("local",["type":"review_escape","allowed":false])
                outcome = .declined
                refusal = nil
            }
            if let refusal { outcome = .invalidated(refusal) }
            if outcome == .approved && interrupted() { outcome = .invalidated(.input) }
            if turn == approvalTurn, let candidate, outcome == .approved {
                pendingSubmission = candidate
                pendingSubmission?.at = Date()      // The countdown has run. This is the time of the press.
            }
        } else {
            audio.confirming = true
            outcome = await confirm(pending) ? .approved : .declined
            if outcome == .approved && interrupted() { outcome = .invalidated(.input) }
        }
        var event: Object = ["type":"review_validated","allowed":outcome == .approved]
        if case .invalidated(let change) = outcome { event["reason"] = change.rawValue }
        log.write("local",event)
        if outcome == .declined, reviewSource != "model" { audio.suppressAfterDenial = true }
        audio.confirming = false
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
        try await sustain(renew:renews && !denyRisky,deadline:deadline) { seed in
            let device = request.makeDevice()
            if self.speakerEnabled { try device?.enableOutput() }
            defer { self.renderedBuffers += device?.renderedBuffers ?? 0 }
            return try await self.attempt(request,seed:seed,device:device,key:key,deadline:deadline,denyRisky:denyRisky,confirm:confirm)
        }
    }

    // Commands of this act that ran before its card opened: open_app and what stood before the click on Send.
    private var ranFirst: (call: String?, count: Int)?
    private func unrun(_ call: String?) -> String {
        guard let ranFirst, let call, ranFirst.call == call else { return unrun(0) }
        if let lastEffect { ledger.stopped(callID:lastEffect) }
        return unrun(ranFirst.count)
    }
    private func unrun(_ before: Int) -> String {
        before == 0 ? "The action did not run. 0 inputs were posted."
            : "The commands before the card ran (\(before)). The press on the card did not run."
    }
    // What the user saw on the card and how it ended.
    private func recordCard(_ card: String, _ outcome: ToolBridge.Review, of own: Card, call: String?, host: Bool, turn: Int) {
        let end = switch reviewSource {
        case "typed": "the user typed"
        case "model": "the assistant called stop"
        case "escape": "the user pressed Escape"
        case "tab": "the user pressed Tab"
        case "button": "the user clicked a button on it"
        case "countdown": "the countdown ended"
        case "timeout": "time ran out"
        case "unavailable", "interrupted": "it was interrupted"
        default: "it closed"
        }
        conversation.card(card,call:call)
        if outcome == .approved { approvedCard = (end,own,host,turn) }     // Recorded with its count once it has run.
        else {
            recordOutcome("a card was shown and \(end). " + unrun(call),
                          expiredReview ? .expired : .stopped,card:own,host:host,turn:turn)
        }
    }
    // Approved, and no result came. Mostly a stop or the user's hands before the action began.
    private func dropApprovedCard() {
        guard let left = approvedCard else { return }
        approvedCard = nil
        let began = effectCard.map { $0.call == left.card.call } ?? false
        recordOutcome("a card was shown and \(left.end). "
                        + (began ? "The action began and its outcome is unknown." : unrun(left.card.call)),
                      began ? .cutOff : .notRun,card:left.card,host:left.host,turn:left.turn)
    }

    // The transport and the offline packet tests share the exact review binding.
    package func reviewHandler(bridge: ToolBridge, denyRisky: Bool,
                               confirm: @escaping (String) async -> Bool) -> (String) async -> ToolBridge.Review {
        { [weak self] pending in
            guard let self else { return .declined }
            var shown: String?
            let call = brain?.pendingCall, host = brain?.hostTurn == true, own = card ?? newCard(nil), turn = approvalTurn
            approvedCard = nil
            let outcome = await self.review(pending,bridge:bridge,denyRisky:denyRisky) { card in
                shown = card
                return await confirm(card)
            }
            if let shown { self.recordCard(shown,outcome,of:own,call:call,host:host,turn:turn) }
            return outcome
        }
    }

    private func attempt(_ request: Request, seed: [String]?, device: WaveDevice?, key: String,
                         deadline: ContinuousClock.Instant?, denyRisky: Bool,
                         confirm: @escaping (String) async -> Bool) async throws -> String {
        // A rebuilt connection may start while the user has control. It then starts paused.
        if seed != nil { absorbInput(); if let stopped { return stopped } } else { try checkInput() }
        #if DEBUG
        try checkMicrophone(device)
        #endif
        let session = try Session(model: .live, wave: device, log: log, config: configuration)
        #if DEBUG
        let transport: any Brain = meter.map { MeteredTransport(session,meter:$0) } ?? session
        #else
        let transport = session
        #endif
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
        bridge.onAttachment = { [weak self] name,window in
            guard let self else { return }
            self.selectedFile = window != nil && window == self.requestWindow ? name : nil
        }
        bridge.clearPointers = clearPointers
        bridge.clearPointer = clearPointer
        bridge.onRefusedCheck = { [weak self] stage,reason in
            self?.log.write("local",["type":"input_check","stage":stage.rawValue,"reason":reason])
        }
        // Weak for the reason given at enableObservation.
        let live = LiveBrain(transport: transport, log: log, settle: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await settled(ordinary:false)
        }, capture: { [weak self] in
            guard let self else { throw CancellationError() }
            return try picture(bridge)
        }, execute: { [weak self] act, approved in
            guard let self else { throw CancellationError() }
            try checkInput()
            try Self.preflight(mic: device == nil)
            try beforeAct?(act)
            #if DEBUG
            if let refused = confinedRefusal(act,approved:approved) { return refused }
            #endif
            do { try boundary?.check(act) }
            catch { return BatchResult(Array(repeating: .invalid, count: act.commands.count), note: String(describing: error)) }
            let result = await run(act,approved:approved,bridge:bridge)
            try checkInput()
            if !result.results.contains(.confirm) && !result.results.contains(.interrupted) {
                if boundary != nil { try await Task.sleep(for: .milliseconds(450)) }
                try checkInput()
                try await boundary?.observed(act, result)
            }
            return result
        }, review: reviewHandler(bridge:bridge,denyRisky:denyRisky,confirm:confirm))
        attachCapture(live)
        enableObservation(live)
        secureInput = { IsSecureEventInputEnabled() }
        attachTasks(live)
        live.seed = seed ?? []
        live.onExpiry = { [weak self] at in
            guard let self else { return }
            policy.connected(expiresAt:clock.now + .seconds(at - Date().timeIntervalSince1970))
        }
        live.endOnRefusal = denyRisky
        live.denyUnscopedActions = denyRisky && boundary == nil
        live.initialFrameReady = onReady != nil
        live.onAct = onAct
        live.onActEnd = onActEnd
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
