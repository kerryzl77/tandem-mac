import CryptoKit
import Foundation
import TandemCore
import TandemInput

public struct Repetitions {
    private var previous: [Command?] = []
    private var count = 0
    private var last: Int?
    public init() {}

    public mutating func record(_ commands: [Command?]?, screen: Int) -> Bool {
        defer { last = screen }
        if last != screen { count = 0 }
        guard let commands else { return false }
        count = last == screen ? (commands == previous ? count + 1 : 1) : 0
        previous = commands
        return count >= 3
    }
}

/// Single consumer of completed Responses events. Replays use the same path
/// with a recorded stream, an in-memory sink and synthetic screen frames.
@MainActor
public final class LiveBrain: Brain {
    public typealias Snapshot = (frame: Frame, jpeg: Data, fingerprint: Int)
    private let transport: any Brain
    private let log: any SessionLog
    private let capture: () throws -> Snapshot
    private let execute: (Act, Bool) async throws -> BatchResult
    private let review: (String) async -> ToolBridge.Review
    private let settle: () async throws -> Bool
    private var progress = Progress()
    private var nextTurn = false
    private var nudged = false
    package var clock: any SessionClock = SystemSessionClock()
    private let silenceDelay: Duration
    private var silence: Task<Void, Never>?
    private var seen = Set<String>()   // Deduplicate for the whole connection.
    private var requestCalls = 0
    private var repetitions = Repetitions()
    private var started = false
    private var closed = false
    private var answer: String?
    private var hadTool = false
    public private(set) var acts = 0
    public var onAnswer: ((String) -> Void)?
    public var onRequestStop: (() -> Void)?
    public var onApprovedBatchEnd: (() -> Void)?
    public var initialFrameReady = false
    public var onSpeech: (() -> Void)?
    public var onVoiceReply: ((String) -> Void)?
    private var hearing = false
    private var spoken = ""
    package var onRecovery: ((String) -> Void)?
    public var onAct: (() -> Void)?
    public private(set) var actionPhrase = ""
    static func phrase(for arguments: String) -> String {
        let data = Data(arguments.utf8)
        if let fields = try? JSONSerialization.jsonObject(with:data) as? Object,
           let status = fields["status"] as? String {
            let words = status.split(whereSeparator: \.isWhitespace).joined(separator:" ")
            if !words.isEmpty && words.count <= 58 { return words }
        }
        guard let act = try? JSONDecoder().decode(Act.self,from:data) else { return "Checking the screen" }
        switch act.commands.last ?? nil {
        case .openApp(let name): return "Opening " + String(name.prefix(40))
        case .type: return "Entering text"
        case .click: return "Selecting a control"
        case .scroll: return "Scrolling"
        case .key: return "Using the keyboard"
        case .wait: return "Waiting for the screen to update"
        case nil: return "Checking the screen"
        }
    }
    public var onResumeSpeech: (() -> Bool)?

    // A takeover ends the right to act on any previous frame. The transport,
    // conversation, call deduplication and session log live until explicit Stop.
    public private(set) var paused = false
    private var requests = ResponseLedger()
    private var epoch: Int { requests.epoch }
    private var creates: Int { requests.creates }
    private var awaitingTurn = false
    private var turnRead = false   // Words that will end awaitingTurn are queued.
    private var latestFrame: String?
    private var latestFrameCreate = 0   // The newest request already sent when that frame was.
    private var taskText = ""
    private var pausedTask: String?
    // Typed requests no turn has carried yet, oldest first. Each goes out once, whole, as its own message.
    private var unsent = [(revision: Int, text: String)]()
    private var deferredInitialFrame = false
    private var takeover: Object?   // Repeated by a silence retry until the model responds.
    // Experiment. Without it, look ignores change_ms.
    // It takes the time limit and the frame that may serve as the baseline.
    package var observe: ((Int, String?) async throws -> ScreenChange)?
    private var watching: (call: String, start: ContinuousClock.Instant)?
    private var watched = false        // Once set, every act must cite the newest frame.
    // The app saw the screen settle on a change after the last screenshot.
    package var changedSinceShot = false
    private var settledFrame: String?  // The last frame, if settled and nothing has happened since.
    private var ended = false          // No more events will arrive.
    // What Tandem sent of a type command that physical input interrupted. It
    // expires with the takeover note. The log receives only the count.
    package var interruptedText: () -> String = { "" }
    private static let typedTail = 24   // Characters
    private typealias Typed = (count: Int, tail: String)
    private var typed: Typed?
    // The receipt for a partial watch edit belongs only to the same goals and revisions.
    private var watchKeys = [String:Int]()
    private var interruptedWatch: (keys:[String:Int], typed:Typed)?
    // Words that interrupted a tool. The service may never delegate them, so
    // Tandem asks once they stop. Fragments within one utterance are logged up
    // to 1.03 seconds apart, and nothing marks its end.
    private struct Speech {
        let posted: Int
        var goal: String?          // The request it interrupted.
        var words = ""
        var complete = false       // The words are no longer partial.
        var waiting = true         // A recovery may still be sent.
        var touched = false        // Physical input followed.
        var settled = false        // The model has acted on it or answered.
        var request: Int?          // Newest create that carried the words.
        var winner: String?        // First response of this turn. Others are retired
        var locked = true          // until new words are heard.
        var pending: Bool { !settled && LiveBrain.hasWords(words) }
    }
    private static let speechQuiet = Duration.seconds(2)
    // A spoken request that Live answered itself, or ignored, without handing it to the
    // desktop assistant. Nothing was done for it. Once the user has
    // been quiet this long, Tandem hands the words over itself, once. In live runs Live's
    // own delegation followed the last word within one second.
    package static let handoffQuiet = Duration.seconds(4)
    private var unhanded = ""
    private var handoff: Task<Void, Never>?
    private var withheld = false      // The voice replied to these words with no work behind it.
    // Set when a spoken turn starts with no response behind it, and kept until a response
    // for it has ended. A delegation or a new response is not a result, so the voice's
    // words in between are never shown, whatever order the events arrive in.
    private var voiceUnbacked = false
    private var withheldLogged = false
    private var handoffPending: Bool { Self.hasWords(unhanded) }
    // The spoken request being heard, without any request it interrupted. The app numbers requests
    // by its turn, so late words, a late delegation, a retry and a handoff all stay one request.
    private struct Heard {
        var turn = 0
        var words = ""         // Empty while the current request was typed or the app's own.
        var tail = ""          // Heard after the words went to the assistant: their late end, or new words.
        var answered = false
    }
    private var heard = Heard()
    // The turn's number on this connection and its words so far.
    package var onSpokenRequest: ((Int, String) -> Void)?
    private func hearRequest(_ delta: String, new: Bool) {
        if new { heard = Heard(turn:heard.turn + 1) }
        heard.words = Self.shorten(heard.words + delta,to:Self.copyLimit).text
        reportHeard()
    }
    private func reportHeard() {
        guard Self.hasWords(heard.words) else { return }
        let words = Self.shorten(heard.words + heard.tail,to:Self.copyLimit).text
        onSpokenRequest?(heard.turn,log.safe(words.trimmingCharacters(in:.whitespacesAndNewlines)))
    }
    // The tail was a request of its own. The one before it keeps only its own words.
    @discardableResult private func splitHeard() -> Bool {
        guard Self.hasWords(heard.tail) else { return false }
        let tail = heard.tail
        heard.tail = ""
        reportHeard()
        hearRequest(tail,new:true)
        return true
    }
    // Spoken while a typed request or a watch check was running, and never handed over.
    private func claimHeard() { if !Self.hasWords(heard.words) { splitHeard() } }
    private var speech: Speech?
    private var quietSpeech: Task<Void, Never>?
    private var confirming = false
    private var displaced: String?   // Still running behind a retired response.
    package var speechPending: Bool { speech?.pending == true }
    private var interruptedSpeechEpoch: Int?
    private var queuedTools = Set<String>()
    package var onResponseActivity: ((Bool) -> Void)?
    private var followUpDuringTool = false
    private var toolOutstanding: Bool { pendingCall != nil || !queuedTools.isEmpty }
    private var delegated = false
    private var seenMarkers = Set<String>()
    private var speechFragment = ""
    private var completedCommands = 0
    private var pendingCall: String?
    private var activeTool: Task<String?,Error>?
    // Result counters are sampled synchronously before a cancelled task unwinds.
    public var postingCounts: () -> (characters:Int,events:Int) = { (0,0) }
    public var onSpeechInterruption: (() -> Bool)?
    private var baseline = (characters:0,events:0)
    private var responseID: String?
    private var retired = Set<String>()
    private func selectResponse(_ id: String?) {
        if let old = responseID, old != id {
            retired.insert(old)
            if let id, requests.announced.contains(id) { lingering = old }
        }
        responseID = id
    }
    // Still open when a delegated response was announced in its place. Until that one begins,
    // output that names no response is this one's.
    private var lingering: String?
    private func receipt() -> Object {
        let now = postingCounts()
        return ["posted_characters": now.characters - baseline.characters,
                "posted_events": now.events - baseline.events,
                "screen_checked":false,
                "note":"Counts are input posted for this tool, not verified edits. The screen has not been checked since. Inspect a new frame before describing progress or continuing. Previous approvals expired."]
    }
    // A quiet recheck keeps the request, whereas an explicit follow-up
    // displaces it even if the old response has not been assigned an ID yet.
    private var requestRevision: Int { requests.revision }
    private var typedRevision: Int?
    private var horizon = 0         // Newest create when the current response began.
    // The reply that seems to answer a create after a tool result, and the newest such create whose
    // reply completed. The service also starts responses for speech, and its words can trail them.
    // So a completed reply proves receipt only if the connection ends with no sign of speech.
    private var reply: (id: String, serial: Int)?
    private var answered = 0, spoke = false
    private var wordsHeard = false            // Since the last spoken turn, recovery or typed request.
    private var wordless = Set<String>()      // Delegated with nothing said and nothing asked.
    private var early: String?                // The newest of them, until its response begins.
    private var overtaken = Set<String>()     // Began for a request that a newer one had replaced.
    private var cancelledResponses = Set<String>()
    private var cancelledAt: ContinuousClock.Instant?
    var onResponseRetired: ((String) -> Void)?
    public var currentRequest: String { log.safe(taskText) }

    @discardableResult public func pause(reason: String = "user_input") throws -> String {
        if reason == "stop" { deferredInitialFrame = false; unsent = [] }
        guard !closed, !paused else { return pausedTask ?? "" }
        claimHeard()
        deferredInitialFrame = false
        cancelRecovery(reason)
        endWatch(reason)
        settledFrame = nil
        requests.interrupt()
        paused = true
        awaitingTurn = true
        turnRead = false
        silence?.cancel()
        latestFrame = nil
        takeover = nil
        if reason != "user_input" { typed = nil }
        else if pendingCall != nil, postingCounts().characters > baseline.characters {
            let text = interruptedText()
            typed = text.isEmpty ? nil : (text.count,String(text.suffix(Self.typedTail)))
        }
        if reason != "speech" { early = nil }
        delegated = false
        queuedTools.removeAll()
        // A new delegation may already own responseID before its transcript.
        let keepResponse = reason == "speech" && followUpDuringTool
        onResponseActivity?(keepResponse)
        followUpDuringTool = false
        interruptedSpeechEpoch = reason == "speech" ? epoch - 1 : nil
        if pausedTask == nil { pausedTask = (speechPending ? speech?.goal : nil) ?? log.safe(taskText) }
        if reason == "speech" {
            if speechPending { pausedTask = log.safe(taskText) }
            foldUnsent()
            speech = Speech(posted:pendingCall == nil ? 0 : postingCounts().characters - baseline.characters,
                            waiting:!keepResponse && !confirming)
            // Nothing that began before the words may answer them.
            cancelledResponses.formUnion(retired)
        } else if speechPending || speech?.settled == true {
            speech?.touched = true
            speech?.complete = true
            speech?.winner = nil
            speech?.request = nil
        } else { speech = nil }
        hearing = false
        spoken = ""
        speechFragment = ""
        nextTurn = true
        answer = nil
        hadTool = false
        nudged = false
        repetitions = Repetitions()
        progress = Progress()
        activeTool?.cancel()
        if !keepResponse {
            retireResponse()
            for id in requests.announced { retireResponse(id) }
        }
        if let id = pendingCall { try interrupt(id,reason:reason) }
        return pausedTask ?? ""
    }

    public func resume() {
        guard paused, !closed else { return }
        paused = false
        // A physical interruption is not a new user request. Keep its tool budget.
    }

    public func reassess() async throws {
        guard !closed, !paused, awaitingTurn else { return }
        if deferredInitialFrame {
            // A connection restored without a request still owes its first frame.
            // Return to idle without asking the model to invent a turn.
            let turn = epoch
            try await picture()
            try checkTurn(turn)
            awaitingTurn = false
            return
        }
        guard pausedTask != nil else { return }
        // In the app a recheck follows the user's own hands, so it never ends anything.
        if chargeCall() == .stalled, onAnswer == nil { throw SessionIssue.toolLimit }
        let turn = epoch
        try await picture()
        try checkTurn(turn)
        guard awaitingTurn else { return }
        awaitingTurn = false
        nextTurn = false
        for request in unsent { try message(request.text) }
        try requestAfterResult("quiet",continuing:false)
        unsent = []
    }

    // Typed requests this connection never sent. A replacement takes them over, still unsent.
    package var unsentRequests: [String] { unsent.map(\.text) }
    package func carry(_ requests: [String]) {
        for request in requests {
            self.requests.beginRequest()
            unsent.append((requestRevision,request))
        }
    }
    // Sends what was carried over, once, in one turn. While paused, the turn after the quiet does it.
    package func sendCarried() async throws {
        guard !closed, !paused, let last = unsent.popLast() else { return }
        try await submit(last.text)
    }

    // Spoken words decide what becomes of typed ones that never went out. The note lists them all,
    // and they are not sent as requests later.
    private func foldUnsent() {
        guard !unsent.isEmpty else { return }
        var all = unsent.map { log.safe($0.text) }
        if let pausedTask, pausedTask != all.first { all.insert(pausedTask,at:0) }
        pausedTask = all.joined(separator:"\n")
        unsent = []
    }

    // A handoff waiting for its screenshot. A typed request still replaces it.
    private var handing: Task<Void, Never>?
    private func clearHandoff() {
        unhanded = ""
        withheld = false
        handoff?.cancel()
        handoff = nil
    }
    private func armHandoff() {
        handoff?.cancel()
        let deadline = clock.now + Self.handoffQuiet
        handoff = Task { [weak self, clock] in
            do { try await clock.sleep(until:deadline) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.handOver()
        }
    }
    private func handOver() async {
        guard !closed, !paused, handoffPending else { return }
        // Other work is under way. Ask once it has ended.
        guard responseID == nil, requests.announced.isEmpty, !toolOutstanding, activeTool == nil else { armHandoff(); return }
        let words = unhanded.trimmingCharacters(in:.whitespacesAndNewlines), direct = withheld
        handing = handoff
        defer { handing = nil }
        handoff = nil       // This task. Clearing must not cancel it.
        clearHandoff()
        let turn = epoch
        do {
            hostTurn = false
            owed = true
            wordsHeard = false
            early = nil
            delegated = false
            hearing = false
            nextTurn = false
            taskText = words
            requestCalls = 0
            stalledWindows = 0
            completedCommands = 0
            try await picture()
            try checkTurn(turn)
            awaitingTurn = false
            log.write("local",["type":"voice_handoff","direct_reply":direct,"characters":words.count])
            var note = "The user said this aloud. It was not passed on to you, so nothing has been done or checked for it yet."
            if direct { note += " The voice replied on its own. That reply has nothing behind it." }
            try text(note + "\nThe user's words: " + words)
        } catch where Task.isCancelled || turn != epoch { return }
        catch {
            log.write("local",["type":"voice_handoff_failed","reason":log.safe(String(describing:error))])
            close()
        }
    }

    // Returns whether words were waiting to be sent.
    @discardableResult package func cancelRecovery(_ reason: String) -> Bool {
        clearHandoff()
        speech?.waiting = false
        guard let task = quietSpeech else { return false }
        task.cancel()
        quietSpeech = nil
        log.write("local",["type":"speech_recovery","state":"cancelled","reason":reason])
        return true
    }

    private func hear(_ delta: String) {
        guard let heard = speech?.words else { return }
        let words = Self.hasWords(delta)
        if words && (speech?.request != nil || speech?.winner != nil) { speech?.locked = false }
        guard speech?.settled == false, words || speechPending else { return }
        // A reply to the last recovery cannot know the new words. Revoke
        // it before it can act, even if it can still name the current frame.
        // Leave a fresh spoken delegation alone. Its transcript can trail it.
        if words, speech?.request != nil, speech?.waiting == false,
           !paused, !toolOutstanding, !confirming,
           responseID.map({ requests.matched($0) == true || cancelledResponses.contains($0) }) ?? true {
            silence?.cancel()
            requests.beginRequest()
            if let responseID {
                retired.insert(responseID)   // Even a Stop would belong to the old words.
                retireResponse(responseID)
            }
            speech?.waiting = true
        }
        speech?.words = keep(heard + delta)
        guard words, speech?.waiting == true else { return }
        if quietSpeech == nil { log.write("local",["type":"speech_recovery","state":"armed"]) }
        quietSpeech?.cancel()
        let deadline = clock.now + Self.speechQuiet
        quietSpeech = Task { [weak self, clock] in
            do { try await clock.sleep(until:deadline) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.recoverSpeech(deadline)
        }
    }

    private func recoverSpeech(_ deadline: ContinuousClock.Instant) async {
        guard !closed, !paused, speech?.waiting == true else { return }
        // The Mac slept. Words this old may no longer be what the user wants.
        guard clock.now < deadline + .seconds(30) else { cancelRecovery("late"); return }
        let turn = epoch
        do {
            speech?.complete = true
            try await picture()
            // The interrupted response keeps its unnamed output but loses its rights.
            if let responseID { retired.insert(responseID) }
            if speech?.request == nil { requests.beginRequest() }
            awaitingTurn = false
            nextTurn = false
            onSpeech?()
            try requestAfterResult("speech",continuing:false)
            speech?.waiting = false
            quietSpeech = nil
            wordsHeard = false
            early = nil
            log.write("local",["type":"speech_recovery","state":"sent"])
        } catch where Task.isCancelled || turn != epoch { return }
        catch {
            log.write("local",["type":"speech_recovery","state":"failed","reason":log.safe(String(describing:error))])
            close()
        }
    }

    // The default is not to continue: the words may well be "stop".
    private func speechNote(_ speech: Speech) -> Object {
        let words = log.safe(speech.words.trimmingCharacters(in:.whitespacesAndNewlines))
        var state = "The user spoke and the action was interrupted. Characters posted: \(speech.posted). "
        if speech.touched { state += "Then the user used the Mac, and input is now quiet. Keep all user edits. " }
        if !words.isEmpty { state += "The user's new request\(speech.complete ? "" : " so far"), in their words: “\(quoted(words))” " }
        state += "If they ask to stop, call stop. Honor a pause, refusal or replacement immediately. For a question or aside, answer briefly and continue unfinished work. Apply corrections and preserve unaffected tasks. If unclear, ask before acting. Verify prior effects on the new frame. No prior approval carries over."
        return ["previous_request":quoted(speech.goal ?? ""), "posted_characters":speech.posted,
                "current_request":quoted(speech.complete ? words : log.safe(taskText)), "state":state]
    }

    // One response answers a spoken turn. A late delegation, a duplicate or an
    // answer to a replaced create must not act as well. Responses to the
    // winner's own tool results are matched to newer creates and pass.
    private func losesTurn(_ id: String, _ issued: ResponseLedger.Pending?) -> Bool {
        guard let turn = speech, turn.locked else { return false }
        if let issued, !requests.isCurrent(issued) { return false }
        guard let winner = turn.winner else {
            cancelRecovery("response")
            speech?.winner = id
            return false
        }
        return winner != id && (issued?.serial ?? 0) <= turn.request ?? 0
    }

    // Nothing the user says or types is cut off silently.
    // A typed request goes to the service whole, or is refused whole with the draft kept.
    public static let typedLimit = 200_000
    // Tandem's own copy of a spoken request grows as words arrive. Past this size the
    // copy keeps the opening and the newest words, with a visible marker where the
    // middle was left out. The newest words are kept because a correction comes last.
    static let copyLimit = 65_536
    static let omitted = "\n[… words in the middle are left out of this copy. The start and the newest words are kept …]\n"
    static func shorten(_ text: String, to limit: Int) -> (text: String, cut: Bool) {
        guard text.count > limit else { return (text,false) }
        let room = max(0,limit - omitted.count), head = room / 4
        return (String(text.prefix(head)) + omitted + String(text.suffix(room - head)),true)
    }
    private func keep(_ text: String) -> String {
        let kept = Self.shorten(text,to:Self.copyLimit)
        if kept.cut { log.write("local",["type":"request_copy_shortened","characters":text.count]) }
        return kept.text
    }
    // A request repeated inside a note to the model stays within this size, marked the same way.
    static let noteLimit = 16_384
    private func quoted(_ text: String) -> String { Self.shorten(text,to:Self.noteLimit).text }

    // Every 48 tool calls the model is told to take stock. Work then carries on.
    // A window with no desktop effect and no task update gets one warning.
    // A second such window in a row ends that request only. The session and other tasks stay.
    static let callWindow = 48
    private var windowProgress = false
    private var checkpointDue = false
    private var stalledWindows = 0
    public private(set) var checkpoints = 0
    public func noteProgress() { windowProgress = true }
    private enum Charge { case ok, stalled }
    private func chargeCall() -> Charge {
        if requestCalls >= Self.callWindow {
            requestCalls = 0
            checkpoints += 1
            if windowProgress { stalledWindows = 0 } else { stalledWindows += 1 }
            windowProgress = false
            checkpointDue = true
            log.write("local",["type":"checkpoint","count":checkpoints,"stalled":stalledWindows])
            if stalledWindows >= 2 { return .stalled }
        }
        requestCalls += 1
        return .ok
    }
    static let stalledNote = "Checkpoint: the last 48 tool calls changed nothing on the Mac. If you are waiting for something, record it as a wait on the task and stop calling tools. Otherwise try a different safe approach or tell the user what is blocking you."
    public static let stalledAnswer = "I stopped that request because it was not making progress. Other tasks are unchanged."
    // Ends the request that is running and nothing else.
    private func endStalledRequest(_ call: Call) throws {
        log.write("local",["type":"request_stalled","call_id":call.id])
        onRequestStop?()
        try interrupt(call.id,reason:"no_progress")
        retireResponse()
        stalledWindows = 0
        requestCalls = 0
        checkpointDue = false
        taskText = ""
        onStalled?()
        let note = "Tandem ended that request because 96 tool calls in a row changed nothing. Do not continue it. Tell the user briefly. Other open tasks and waits are unchanged."
        try send(["type": "response.item.create", "event_id": UUID().uuidString,
                  "item": ["type": "message", "role": "user",
                           "content": [["type": "input_text", "text": note]]] as Object])
        owed = false
        onAnswer?(Self.stalledAnswer)
    }
    public var onStalled: (() -> Void)?
    static let checkpointNote = "Checkpoint: this request has used many tool calls. Check this frame, say in one line what is finished and what remains, then continue with what remains. Do not repeat finished work."

    // Live rejects response.cancel. Keep consuming the stream and ignore stale
    // actions and replies by response ID, even after the next turn starts.
    private func retireResponse(_ named: String? = nil) {
        guard let id = named ?? responseID, cancelledResponses.insert(id).inserted else { return }
        cancelledAt = clock.now
        log.write("local",["type":"response_retired","response_tag":Self.tag(id)])
        onResponseRetired?(id)
    }

    // Return one terminal result, without capturing the user's desktop or
    // scheduling another response. A partial command may already have posted.
    private func interrupt(_ id: String, reason: String = "user_input") throws {
        var result = receipt()
        if pendingCall == id { pendingCall = nil }
        else { result["posted_characters"] = 0; result["posted_events"] = 0 }
        result["status"] = "interrupted"
        result["reason"] = reason
        result["completed_commands"] = completedCommands
        try toolOutput(id, result)
        log.write("local",["type":"interrupted_call","call_id":id,"reason":reason])
    }

    private func toolOutput(_ id: String, _ result: Object) throws {
        let label = String(decoding:try JSONSerialization.data(withJSONObject:result),as:UTF8.self)
        let item: Object = ["type":"function_call_output","call_id":id,
                            "output":[["type":"input_text","text":label]]]
        try send(["type":"response.item.create","event_id":UUID().uuidString,"item":item])
    }

    private func checkTurn(_ turn: Int) throws {
        guard !closed, !paused, turn == epoch else { throw InputFailure.interrupted }
    }

    public func submit(_ request: String) async throws {
        guard request.count <= Self.typedLimit else { throw SessionIssue.requestTooLong }
        owed = true
        hostTurn = false
        let turn = epoch
        try checkTurn(turn)
        cancelRecovery("typed")
        handing?.cancel()
        voiceUnbacked = false
        if let id = watching?.call {
            endWatch("typed")
            activeTool?.cancel()
            try interrupt(id,reason:"typed")
        }
        heard = Heard(turn:heard.turn)
        // Typed words replace the spoken ones, including in the note.
        if speech?.settled == false { speech?.words = request; speech?.complete = true }
        else { speech = nil }
        requests.beginRequest()
        wordsHeard = false
        early = nil
        // An unasked response the service would not cancel may still be running. Until it ends,
        // output that names no response is its own and stays dropped. It is never this request's.
        if let running = responseID, unasked.contains(running), cancelledResponses.contains(running) {}
        else { selectResponse(nil) }
        followUpDuringTool = false
        delegated = false
        interruptedSpeechEpoch = nil
        baseline = postingCounts()
        taskText = request
        let revision = requestRevision
        typedRevision = revision
        unsent.append((revision,request))
        takeover = nil
        typed = nil
        speechFragment = ""
        completedCommands = 0
        requestCalls = 0
        windowProgress = false
        checkpointDue = false
        stalledWindows = 0
        nextTurn = false
        hearing = false
        try await picture()
        try checkTurn(turn)
        awaitingTurn = false
        speech = nil
        // A newer request may have taken this one along already.
        guard unsent.contains(where:{ $0.revision == revision }) else { return }
        for earlier in unsent where earlier.revision < revision { try message(earlier.text) }
        try text(request)
        unsent.removeAll { $0.revision <= revision }
    }
    public var events: AsyncStream<Data> { transport.events }

    public convenience init(transport: any Brain, log: any SessionLog,
                silenceDelay: Duration = .seconds(20),
                settle: @escaping () async throws -> Bool = { true },
                capture: @escaping () throws -> Snapshot,
                execute: @escaping (Act, Bool) async throws -> BatchResult,
                confirm: @escaping (String) async -> Bool) {
        self.init(transport:transport,log:log,silenceDelay:silenceDelay,settle:settle,capture:capture,execute:execute,
                  review:{ await confirm($0) ? .approved : .declined })
    }

    package init(transport: any Brain, log: any SessionLog,
                silenceDelay: Duration = .seconds(20),
                settle: @escaping () async throws -> Bool = { true },
                capture: @escaping () throws -> Snapshot,
                execute: @escaping (Act, Bool) async throws -> BatchResult,
                review: @escaping (String) async -> ToolBridge.Review) {
        self.silenceDelay = silenceDelay
        self.transport = transport
        self.log = log
        self.settle = settle
        self.capture = capture
        self.execute = execute
        self.review = review
    }

    public func connect(key: String) async throws { try await transport.connect(key: key) }
    // The backend counts delegated messages and tool results independently of the video stream.
    // Leave headroom for in-flight replies, seeds and inputs the service adds itself.
    package private(set) var history = BackendHistory()
    package var rotateHistory = false
    package var needsContinuation: Bool { !hostTurn && !paused && !confirming && !refusedCurrent && owed }
    package func continueWork() throws {
        guard idle, !refusedCurrent, unsent.isEmpty else { return }
        owed = true
        try message("Continue the interrupted task using the current screenshot and task progress. Verify any prior effect first. Do not repeat a submission.")
        try respond()
    }

    public func send(_ event: Object) throws {
        guard !closed else { throw CancellationError() }
        try transport.send(event)
        history.record(event)
    }
    public func close() {
        guard !closed else { return }
        claimHeard()
        cancelRecovery("end")
        endWatch("end")
        silence?.cancel()
        typed = nil
        interruptedWatch = nil
        closed = true
        activeTool?.cancel()
        transport.close()
    }

    nonisolated public static func risky(_ text: String) -> Bool {
        text.range(of: #"(?i)\b(send|delete|erase|pay|purchase|submit|buy|trash|transfer)\b|发送|删除|支付"#,
                   options: .regularExpression) != nil
    }

    public func text(_ request: String) throws {
        try message(request)
        owed = true
        try respond()
    }

    private func message(_ text: String) throws {
        let item: Object = ["type": "message", "role": "user", "content": [["type": "input_text", "text": text]]]
        try send(["type": "response.item.create", "event_id": UUID().uuidString, "item": item])
    }

    private func respond(replacing: Bool = false, continuing: Bool = false) throws {
        try send(["type": "response.create", "event_id": UUID().uuidString])
        requests.issue(replacing:replacing,continuing:continuing,at:clock.now)
        if !continuing, speech?.winner == nil { speech?.request = creates }
        onResponseActivity?(true)
    }

    private static func tag(_ id: String) -> String {
        SHA256.hash(data:Data(id.utf8)).prefix(3).map { String(format:"%02x",$0) }.joined()
    }

    private func logPair(_ type: String, _ id: String?, _ matched: Bool) {
        if !matched { spoke = true }   // No request from this Mac asked for it.
        var row: Object = ["type":type,"matched_create":matched]
        if let id { row["response_tag"] = Self.tag(id) }
        log.write("receive",row)
    }

    // Responses Live started with nothing said, from their start to their end.
    private var unasked = Set<String>()
    // Live can delegate again with nothing said. Without words or a client
    // create there is no request, so the response may not act, answer or stop.
    private func retireWordless(_ id: String) {
        requests.ignore(id)
        retired.insert(id)
        wordless.insert(id)
        early = id
        log.write("local",["type":"delegation_retired","reason":"no_words","response_tag":Self.tag(id)])
    }

    // A delegation can precede its transcript. Words heard before its response
    // begins restore it.
    private func hearWords(working: Bool) {
        typed = nil
        wordsHeard = true
        guard let id = early else { return }
        early = nil
        wordsHeard = false
        wordless.remove(id)
        retired.remove(id)
        requests.restore(id)
        cancelRecovery("delegation")
        followUpDuringTool = working && responseID != id
        selectResponse(id)
    }

    // Arm only after returning a tool result or a recheck. The previous response's
    // completion is bookkeeping. The next one's creation disarms it: a slow
    // response still needs the frame it was given.
    private func requestAfterResult(_ id: String, continuing: Bool = true) throws {
        // Safe boundary after the result has been recorded. Do not cut through a command.
        if rotateHistory && continuing && history.urgent && !confirming && !hearing && !speechPending && !handoffPending {
            throw BackendHistory.Rollover()
        }
        try respond(continuing:continuing)
        askAgain(after:silenceDelay,["type":"silence_retry", "call_id":id])
    }

    // The service can answer two requests made close together with one response. That response is
    // matched to the older request and dropped, because it may not have seen the newer one. If the
    // newer request then gets no response of its own, it is asked for once more.
    static let mergedQuiet: Duration = .seconds(3)
    static let mergedNote = "Your last response was not used and none of its actions ran. "
        + "Continue with the newest request, from this new screenshot."

    private func askAgain(after delay: Duration, _ row: Object, note: String? = nil) {
        silence?.cancel()
        let deadline = clock.now + delay, request = requestRevision
        silence = Task { [weak self, clock] in
            do { try await clock.sleep(until:deadline) } catch { return }
            guard let self, !self.closed, !Task.isCancelled else { return }
            // Newer words, or a response that began meanwhile, take its place.
            guard note == nil || self.stillUnanswered(request) else { return }
            self.log.write("local", row)
            if self.speechPending { self.onRecovery?("Rechecking the screen…") }
            let turn = self.epoch
            do {
                if self.takeover != nil || note != nil { try await self.picture() }
                if let note {
                    guard self.stillUnanswered(request) else { return }
                    try self.message(note)
                }
                try self.respond(replacing:true)
                try await clock.sleep(until:clock.now + self.silenceDelay)
                // Neither create was answered. Let the idle rules apply again.
                if !Task.isCancelled, self.responseID.map(self.retired.contains) ?? true {
                    if self.speechPending { self.onRecovery?("Still waiting for a desktop response…") }
                    self.onResponseActivity?(false)
                }
            } catch where Task.isCancelled || turn != self.epoch { return }
            catch {
                self.log.write("local", ["type":"retry_error", "reason":self.log.safe(String(describing:error))])
                self.close()
            }
        }
    }

    private func stillUnanswered(_ request: Int) -> Bool {
        !paused && !awaitingTurn && request == requestRevision && requests.hasCurrent
    }

    nonisolated static func requiresConfirmation(_ chord: [String]) -> Bool {
        guard chord.contains("cmd") || chord.contains("rightcmd") else { return false }
        return ["return","delete","forwarddelete"].contains(chord.last ?? "")
    }

    private func picture(_ call: Call? = nil, result: BatchResult = BatchResult([]),
                         act: Act? = nil, approved: Bool = false, initial: Bool = false,
                         seen: ScreenChange? = nil, watchEdit: Typed? = nil, declined: Bool = false) async throws {
        let turn = epoch
        try checkTurn(turn)
        // A watch has just sampled the screen. Capture before anything else runs.
        let stable = if let seen { seen.settled }
            else { initial ? false : try await settle() }
        try checkTurn(turn)
        try Task.checkCancellation()
        let commands = act?.commands
        let shot = try capture()
        var payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as! Object
        // A declined review ran nothing, so there is no result of Tandem's to check. What was
        // last seen of earlier work still stands.
        if !declined {
            progress.observe(result, act: act, frame: shot.frame.id, stable: stable,
                             approved: approved, look: call?.name == "look")
        }
        payload["screen_changing"] = !stable
        payload["change"] = seen?.outcome.rawValue
        if repetitions.record(commands, screen: shot.fingerprint) {
            payload["repeated_action"] = true
            payload["note"] = "Three identical actions without a screen change. Stop and reassess."
        }
        payload["frame_id"] = shot.frame.id
        payload["type"] = call == nil ? "frame" : "result"
        deferredInitialFrame = false
        latestFrame = shot.frame.id
        latestFrameCreate = creates
        settledFrame = stable ? shot.frame.id : nil
        changedSinceShot = false
        if epoch > 0 {
            if call == nil, speech?.settled == false {
                if let pausedTask { speech?.goal = pausedTask }
                takeover = speech.map(speechNote)
                pausedTask = nil
            } else if let pausedTask, call == nil {
                let current = log.safe(taskText)
                var state = "The user paused Tandem by using the Mac. Input is now quiet. Continue the request: check this new frame, since work may already be complete. Keep all user edits and finish only what is still missing. Ask only if continuing is unsafe or unclear. No prior approval carries over."
                takeover = ["previous_request":quoted(pausedTask)]
                if steered {
                    steered = false
                    state = "The user typed a new instruction while you were working on previous_request. Decide whether it replaces, changes or adds to that request. Keep whatever of the earlier request still stands, including anything you were waiting or watching for, and do the new instruction too. Check this new frame first. Nothing sent before it may be assumed. No prior approval carries over."
                    takeover?["current_request"] = quoted(current)
                } else if current != pausedTask {
                    takeover?["current_request"] = quoted(current)
                    state += " The user has since made a new request. Follow it where the two differ."
                }
                if unsent.count > 1 {
                    state += " The user typed several requests in a row. Each is its own message, in order, and none had been started. Do them all, except where a later one replaces or changes an earlier one."
                }
                takeover?["state"] = state
                self.pausedTask = nil
            }
            if call == nil { payload["takeover"] = takeover }
        }
        if let call { payload["call_id"] = call.id }
        if call != nil, checkpointDue {
            checkpointDue = false
            payload["checkpoint"] = stalledWindows > 0 ? Self.stalledNote : Self.checkpointNote
        }
        if watchEdit != nil { payload["takeover"] = ["state":"This watch check was interrupted. Check this frame first."] }
        if call == nil, let typed = watchEdit ?? typed, var note = payload["takeover"] as? Object {
            note["typed_count"] = typed.count
            note["state"] = "\(note["state"] ?? "") typed_count is how many characters Tandem sent of the text it was typing when interrupted. typed_tail holds the last characters Tandem itself sent. They are reported as sent, not proof that they appear in the document. The user's edits may be next to them. Keep all user edits."
            payload["takeover"] = note
            log.write("local", payload)
            note["typed_tail"] = typed.tail
            payload["takeover"] = note
        } else { log.write("local", payload) }
        for event in try Model.live.picture(shot.frame, jpeg: shot.jpeg, result: payload, callID: call?.id) {
            try send(event)
        }
        if call != nil { pendingCall = nil }
    }

    private func handle(_ call: Call, horizon: Int) async throws -> String? {
        seen.insert(call.id)
        if paused || awaitingTurn {
            try interrupt(call.id)
            return nil
        }
        if chargeCall() == .stalled {
            guard onAnswer != nil else { throw SessionIssue.toolLimit }   // A harness run has one request, so it ends.
            try endStalledRequest(call)
            return nil
        }
        // In a turn the app started, only the screenshot sent with the wake may be acted on.
        if (epoch > 0 || requests.ambiguous || watched || hostTurn) && call.name == "act" &&
            (latestFrame == nil || call.action?.frame_id != latestFrame) {
            try interrupt(call.id, reason:"stale_frame")
            try requestAfterResult(call.id)
            return nil
        }
        // Only that message carried this frame's name, and it cannot be guessed (FrameRecord.name),
        // so everything sent up to it has arrived.
        if let frame = call.action?.frame_id, frame == latestFrame { onDelivered?(latestFrameCreate + 1) }
        takeover = nil
        typed = nil
        speech?.settled = true
        requests.collapse(through:horizon)
        delegated = true
        interruptedSpeechEpoch = nil
        let turn = epoch, request = requestRevision
        baseline = postingCounts()
        pendingCall = call.id
        defer {
            pendingCall = nil
            if queuedTools.isEmpty { followUpDuringTool = false }
        }
        log.write("receive", ["type": "response.output_item.done", "item": [
            "type": "function_call", "call_id": call.id, "name": call.name, "arguments": call.arguments]])
        // A screen inspection starts desktop work even before the first edit.
        // Keep the action count limited to actual act calls.
        if call.name == "act" { acts += 1; settledFrame = nil }
        if call.name == "act" || call.name == "look" {
            actionPhrase = log.safe(Self.phrase(for:call.arguments))
            onAct?()
        }
        do {
            let work = Task {
                try checkTurn(turn)
                return try await perform(call, turn:turn, request:request)
            }
            activeTool = work
            defer { activeTool = nil }
            return try await work.value
        } catch where epoch != turn && !closed {
            // pause() already returned the interrupted output for this call.
            return nil
        } catch let rollover as BackendHistory.Rollover {
            throw rollover
        } catch {
            log.write("local", ["type": "tool_error", "call_id": call.id,
                                "reason": log.safe(String(describing: error))])
            throw error
        }
    }

    private struct Look: Decodable { let change_ms: Int? }

    // Returns nil if a typed request took over and already answered the call.
    private func watch(_ call: Call, _ milliseconds: Int,
                       _ observe: (Int, String?) async throws -> ScreenChange) async throws -> ScreenChange? {
        let turn = epoch
        watching = (call.id,clock.now)
        watched = true
        log.write("local",["type":"observation","state":"started","call_id":call.id,"change_ms":milliseconds])
        let seen: ScreenChange
        do { seen = try await observe(milliseconds,settledFrame) }
        catch where watching == nil && epoch == turn && !closed { return nil }
        try checkTurn(turn)
        guard watching != nil else { return nil }
        if seen.outcome == .cancelled { endWatch("mute") } else { endWatch(seen:seen) }
        return seen
    }

    private func endWatch(_ reason: String? = nil, seen: ScreenChange? = nil) {
        guard let watch = watching else { return }
        watching = nil
        var row: Object = ["type":"observation","state":seen?.outcome.rawValue ?? "cancelled","call_id":watch.call,
                           "total_ms":seen?.totalMs ?? Int((clock.now - watch.start) / .milliseconds(1))]
        row["change_after_ms"] = seen?.changeMs
        row["baseline"] = seen.map { $0.prior ? "prior" : "fresh" }
        row["reason"] = reason
        log.write("local",row)
    }

    private func perform(_ call: Call, turn: Int, request: Int) async throws -> String? {
        if call.name == "look" {
            let window = (try? JSONDecoder().decode(Look.self,from:Data(call.arguments.utf8)))?.change_ms ?? 0
            if let observe, window > 0 {
                guard !ended else { return nil }
                // A typed request arrived before this work began.
                guard request == requestRevision else {
                    try interrupt(call.id,reason:"typed")
                    return nil
                }
                if let reason = progress.refuseWait() {
                    try await picture(call,result:BatchResult([.stale],note:reason))
                } else {
                    guard let seen = try await watch(call,min(window,5000),observe) else { return nil }
                    try await picture(call,result:BatchResult([],note:seen.outcome == .changed ? nil
                        : "No settled change was seen. This does not confirm anything."),seen:seen)
                }
            } else { try await picture(call) }
        } else if call.name == "act", let act = try? JSONDecoder().decode(Act.self, from: Data(call.arguments.utf8)) {
            // A look can supply evidence, but only the user can answer a question.
            if pendingQuestion != nil {
                let held = BatchResult(Array(repeating:.skipped,count:act.commands.count),
                                       note:"Leave the draft untouched. Wait for a new user instruction.")
                try await picture(call,result:held,act:act,declined:true)
                try requestAfterResult(call.id)
                return nil
            }
            if let reason = progress.refusal(act) {
                let denied = BatchResult(Array(repeating: .stale, count: max(1, act.commands.count)), note: reason)
                try await picture(call, result: denied, act: act)
                try requestAfterResult(call.id)
                return nil
            }
            var approved = false
            let risky = act.review != nil || act.commands.contains {
                guard case .key(let chord) = $0 else { return false }
                return Self.requiresConfirmation(chord)
            }
            if risky && act.multipleClicks {
                let denied = BatchResult(Array(repeating:.invalid,count:act.commands.count),
                                         note:"An action requiring review must be separate. No clicks ran.")
                try await picture(call,result:denied,act:act)
                try requestAfterResult(call.id)
                return nil
            }
            var result = risky ? BatchResult([.confirm]) : try await execute(act, false)
            try checkTurn(turn)
            if result.results.contains(.confirm), act.combinesDraftAndSubmit {
                let split = BatchResult(Array(repeating:.skipped,count:act.commands.count),
                    note:"Nothing ran. Draft first. Check the new frame and request the submission separately.")
                try await picture(call,result:split,act:act)
                try requestAfterResult(call.id)
                return nil
            }
            if result.results.contains(.confirm), refusedRevision == requestRevision, !endOnRefusal {
                // The user already said no in this request. Never ask twice or try another way.
                log.write("local", ["type": "decision", "allowed": false, "call_id": call.id, "repeat": true])
                try await picture(call, result: Self.denied(act), act: act, declined: true)
                try requestAfterResult(call.id)
                return nil
            }
            if result.results.contains(.confirm), let reason = reviewGate?() {
                // Nothing is shown to the user and nothing runs. The model can name the task and send it again.
                log.write("local", ["type": "review_withheld", "call_id": call.id])
                invalidReview = nil
                withheldRevision = requestRevision
                let held = BatchResult(Array(repeating: .stale, count: max(1, act.commands.count)), note: reason)
                try await picture(call, result: held, act: act, declined: true)
                try requestAfterResult(call.id)
                return nil
            }
            if result.results.contains(.confirm) {
                invalidReview = nil
                withheldRevision = nil   // The action reached the user. Their answer is what counts now.
                log.write("local", ["type": "needs_confirmation", "call_id": call.id])
                cancelRecovery("confirmation")
                confirming = true
                defer { confirming = false }
                // Never ask about a redacted substitute and execute different text.
                defer { onApprovedBatchEnd?() }
                let decision: ToolBridge.Review
                if log.safe(call.arguments) == call.arguments { decision = await review(call.arguments) }
                else { decision = .declined }
                try checkTurn(turn)
                log.write("local", ["type": "decision", "allowed": decision == .approved, "call_id": call.id])
                if decision == .alreadyAttempted {
                    let held = BatchResult(Array(repeating:.skipped,count:act.commands.count),
                        note:"This exact submission was already dispatched or is unconfirmed. Inspect the destination for a receipt. Do not submit it again. If delivery remains uncertain, explain the duplicate risk and ask before a new attempt.")
                    try await picture(call,result:held,act:act,declined:true)
                    try requestAfterResult(call.id)
                    return nil
                }
                if case .invalidated(let change) = decision, !closed {
                    withheldRevision = requestRevision
                    invalidReview = change
                    onInvalidatedReview?()
                    let note: String
                    switch change {
                    case .countdown, .scope, .intent:
                        note = change.message + " Leave the field untouched. Do not retry this submission in this turn."
                    case .originWindow:
                        note = change.message + " Recheck the user's requested scope. If they required the original window, return there or ask if uncertain. If they requested a new destination, verify it on the current screen and correct window_only. Never repeat the unchanged action."
                    case .differentText, .conversation, .unreadable:
                        note = change.message + " Inspect the new screen. Correct the specific mismatch before retrying. Do not repeat the same action or append another copy. Continue independent work."
                    default:
                        note = change.message + " Check the new screen. If the same requested draft and destination are verified, try the routine send again. Never transfer approval to a different target."
                    }
                    let held = BatchResult(Array(repeating:.stale,count:act.commands.count), note:note)
                    try await picture(call, result: held, act: act, declined: true)
                    try requestAfterResult(call.id)
                    return nil
                }
                guard decision == .approved, !closed else {
                    guard !endOnRefusal, !closed else {
                        // A harness run ends here. Do not send another image or wait for a reply.
                        close()
                        return "REFUSED"
                    }
                    // The effect is denied for the rest of this request. The conversation goes on.
                    refusedRevision = requestRevision
                    onRefused?()
                    try await picture(call, result: Self.denied(act), act: act, declined: true)
                    try requestAfterResult(call.id)
                    return nil
                }
                approved = true
                onApprovedReview?()
                result = try await execute(act, true)
                if !result.results.isEmpty, result.results.allSatisfy({ $0 == .ok }) { onApprovedEffect?() }
                try checkTurn(turn)
            }
            completedCommands += result.results.filter { $0 == .ok }.count
            if result.results.contains(.ok) { windowProgress = true }
            try await picture(call, result: result, act: act, approved: approved)
            onResultSent?(creates)
            if result.results.contains(.interrupted) { return "INTERRUPTED" }
        } else if let appTool, appTools.contains(call.name) {
            // The task list is the app's own record. It touches nothing on the Mac.
            let result = appTool(call.name, call.arguments, !hostTurn)
            try checkTurn(turn)
            log.write("local", ["type": "app_tool", "tool": call.name, "call_id": call.id,
                                "status": result["status"] as? String ?? "", "host_turn": hostTurn])
            try toolOutput(call.id, result)
        } else if let memory, Self.memoryTools.contains(call.name) {
            // Notes are data. The result never includes a screenshot or an approval.
            // A scheduled check can save a useful note, but the user did not ask
            // for it during this turn. Keep automatic notes attributed to Tandem.
            var arguments = call.arguments
            if hostTurn, call.name == "remember",
               var fields = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? Object {
                fields["asked"] = false
                arguments = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
            }
            let result = memory(call.name, arguments)
            try checkTurn(turn)
            log.write("local", ["type": "memory", "tool": call.name, "call_id": call.id,
                                "status": result["status"] as? String ?? ""])
            try toolOutput(call.id, result)
        } else {
            let invalid = Act(frameID: "", commands: [nil])
            let rejected = try await execute(invalid, false)
            try checkTurn(turn)
            try await picture(call, result: rejected, act: invalid)
        }
        try requestAfterResult(call.id)
        return nil
    }

    // Keep reading while the serial consumer is waiting on a key, capture or
    // confirmation. Stop and a distinct speech start can preempt that queue.
    @MainActor private final class Received {
        let outer: Object
        let epoch: Int
        let startsSpeech: Bool
        let horizon: Int
        let unbacked: Bool      // Voice output that arrived with no finished work behind it.
        let spoken: Bool        // A delegation that no request from this Mac asked for.
        init(_ outer: Object, epoch: Int, startsSpeech: Bool = false, horizon: Int = 0, unbacked: Bool = false, spoken: Bool = false) {
            self.unbacked = unbacked
            self.spoken = spoken
            self.outer = outer
            self.horizon = horizon
            self.epoch = epoch
            self.startsSpeech = startsSpeech
        }
    }

    // A harness that scores a refusal ends the session on one. The app keeps it.
    public var endOnRefusal = false
    // The user declined an action in the request that is running now.
    public var refusedCurrent: Bool { refusedRevision == requestRevision }
    private var refusedRevision: Int?
    package var onInvalidatedReview: (() -> Void)?
    private var invalidReview: ToolBridge.Review.Change?
    package var invalidReviewMessage: String? { invalidReview?.message }
    package var pendingQuestion: ToolBridge.Review.Change? {
        guard !hostTurn, withheldCurrent, let invalidReview,
              [.intent,.scope,.countdown].contains(invalidReview) else { return nil }
        return invalidReview
    }
    package func carryQuestion(_ reason: ToolBridge.Review.Change) {
        invalidReview = reason
        withheldRevision = requestRevision
    }
    public var onRefused: (() -> Void)?
    // An action of this request was held back before review and has not been reviewed since.
    private var withheldRevision: Int?
    public var withheldCurrent: Bool { withheldRevision == requestRevision }
    public private(set) var answeredWithheld = false
    public static let withheldAnswer = "One action in this request needs your approval and was not shown to you, because it was not tied to one of the open tasks. It did not run. Ask again if you still want it."
    // Asked before a review is shown. A reason holds the action back unreviewed and unrun.
    public var reviewGate: (() -> String?)?
    // The review cleared one specific action, before anything runs. Then: every
    // command of that approved action ran. A partial or interrupted batch does not report.
    public var onApprovedReview: (() -> Void)?
    public var onApprovedEffect: (() -> Void)?
    // True while onAnswer runs for a request in which the user declined an action. The No holds
    // for the whole request, through any other work, so the app reports that one outcome in its
    // own words: the model's sentence cannot turn a declined action into a finished one. The
    // words name only the declined action. They say nothing about work that did run.
    public private(set) var answeredDeclined = false
    public static let declinedAnswer = "The reviewed action was cancelled."
    // Live delegated new words of the user's as a request of their own while earlier work was
    // open. The app drops a standing No with it. Nothing else lifts one: not words that stay in
    // the running request, a repeated delegation, a revised task, a retry or a new connection.
    public var onNewRequest: (() -> Void)?
    // A new connection inherits a No given on the old one. It holds until the user
    // types or speaks a new request, exactly as on the connection where it was given.
    public func carryRefusal() { refusedRevision = requestRevision }
    // A new connection made while the user's hands are on the Mac starts paused.
    // Nothing is sent or run until the app resumes it and takes a fresh screenshot.
    public func startPaused(_ task: String) {
        guard !closed, !paused else { return }
        // Counted as a takeover, so the first screenshot carries the earlier request
        // and only frames taken after the resume can be acted on.
        requests.interrupt()
        paused = true
        awaitingTurn = true
        latestFrame = nil
        taskText = task
        pausedTask = task.isEmpty ? nil : log.safe(task)
        deferredInitialFrame = task.isEmpty
        log.write("local", ["type": "start_paused"])
    }
    private static func denied(_ act: Act) -> BatchResult {
        BatchResult(Array(repeating: .skipped, count: max(1, act.commands.count)),
                    note: "The user declined this action or did not answer in time. Nothing was sent, deleted or paid. Do not try it again or reach the same effect another way. Only a new request from the user can ask for it again. Tell the user it was not done, then continue with anything else they asked.")
    }

    // A typed instruction arrived while a request was running. The running
    // call ends, old frames lose their rights, and the earlier request is
    // kept for the note that goes with the next screenshot.
    public func yieldToTypedRequest() throws {
        guard !closed, !paused else { return }
        log.write("local", ["type": "typed_steer", "call": pendingCall != nil])
        try pause(reason: "typed")
        steered = true
        resume()
    }
    private var steered = false

    // Long-term memory, when the user has turned it on. Takes the tool name and
    // its arguments and returns the tool result.
    public var memory: ((String, String) -> Object)?
    private static let memoryTools: Set<String> = ["remember", "recall", "forget", "revise"]

    // Tools answered by the app without touching the Mac: (name, JSON arguments, turn started by the user).
    public var appTools = Set<String>()
    public var appTool: ((String, String, Bool) -> Object)?
    // True while the model is working on a turn the app started to check a watch. No user spoke.
    public private(set) var hostTurn = false
    // Nothing is running, queued, paused or being heard.
    public var idle: Bool { !closed && started && !paused && resting }
    private var resting: Bool {
        !awaitingTurn && !toolOutstanding && activeTool == nil
            && responseID == nil && requests.isEmpty && !hearing && !speechPending && !handoffPending
    }
    // Only a reply that was cancelled or replaced is still due, and it has been silent for the usual
    // time. It may name nothing when it resumes, so it cannot be told from a newer reply on this
    // connection. False while the user is owed anything, has the Mac, or has pressed Stop.
    package var stranded: Bool {
        guard started, !closed, !paused, !awaitingTurn, !owed, unsent.isEmpty, !confirming,
              !toolOutstanding, activeTool == nil, !hearing, !speechPending, !handoffPending,
              responseID != nil || !requests.isEmpty else { return false }
        let since = clock.now - silenceDelay
        if let id = responseID {
            guard cancelledResponses.contains(id), let cancelledAt, cancelledAt <= since else { return false }
        }
        return requests.expired(before:since)
    }
    // The user is owed nothing here: no answer, no delegated words and no unsent request.
    // Still readable after the connection ends.
    package var settled: Bool { resting && requests.announced.isSubset(of:cancelledResponses) && unsent.isEmpty && !owed }
    // The user's newest request has had no answer, spoken reply or Stop yet.
    private var owed = false
    // A check the app started may already have sent its frame. Physical input cancels
    // that check, and the scheduler owes a new one. Never displace a user turn or approval.
    package var checkingOnly: Bool {
        hostTurn && !awaitingTurn && unsent.isEmpty && !confirming && !owed
            && !hearing && !speechPending && !handoffPending
    }
    // The user used the Mac while nothing was owed. There is no request to look at again,
    // so the finished one is dropped and nothing is sent.
    package func rearm() {
        guard !closed, !paused, awaitingTurn, unsent.isEmpty else { return }
        awaitingTurn = false
        pausedTask = nil
        if hostTurn, let typed, !watchKeys.isEmpty { interruptedWatch = (watchKeys,typed) }
        typed = nil
        deferredInitialFrame = false
    }
    // The app saw the screen change, or a timed check came due. Send a fresh screenshot
    // with the open watches and let the model decide. False if anything else is going on.
    public func wake(_ note: String, revisions: [String:Int] = [:]) async throws -> Bool {
        guard idle else { return false }
        let turn = epoch
        hostTurn = true
        watchKeys = revisions
        wordsAt = nil
        heard = Heard(turn:heard.turn)
        requestCalls = 0
        log.write("local", ["type": "wake"])
        try send(["type": "response.item.create", "event_id": UUID().uuidString,
                  "item": ["type": "message", "role": "user",
                           "content": [["type": "input_text", "text": note]]] as Object])
        // A new watch may join. An edit from a shared check has no single owner,
        // so only carry it while all original goals and revisions are present.
        let edit = interruptedWatch.flatMap { kept in
            kept.keys.allSatisfy { revisions[$0.key] == $0.value } ? kept.typed : nil
        }
        try await picture(watchEdit:edit)
        try checkTurn(turn)
        if edit != nil { interruptedWatch = nil }
        try respond()
        return true
    }
    // Text for a rebuilt conversation after the connection was renewed. Sent before the first screenshot.
    public var seed = [String]()
    public var onExpiry: ((Double) -> Void)?   // Seconds since 1970 at which the service ends this connection.
    // Sending queues a message on this Mac. It can still be lost if the connection ends.
    // onResultSent: an action's result was queued after this many requests for a response.
    // onDelivered: the service has everything that was queued before this request.
    public var onResultSent: ((Int) -> Void)?
    public var onDelivered: ((Int) -> Void)?
    public static let closedMessage = "Session closed"
    private func handshake(_ event: Object) throws {
        started = true
        log.write("receive", ["type": "session.started"])
        if let expiry = ((event["session"] as? Object)?["expires_at"] ?? event["expires_at"]) as? Double { onExpiry?(expiry) }
        if !seed.isEmpty {
            // One message with ordered parts preserves the task, instructions
            // and uncertain effects without spending an item per past turn.
            let parts = seed.map { ["type":"input_text","text":$0] }
            try send(["type":"response.item.create","event_id":UUID().uuidString,
                      "item":["type":"message","role":"user","content":parts] as Object])
            log.write("local",["type":"seeded","messages":1,"parts":parts.count])
        }
    }

    // The user's Stop control. It ends the current task the way the model's
    // stop tool does and keeps the conversation for the next request.
    public func stopTask() throws {
        guard !closed else { return }
        log.write("local", ["type": "task_stop", "paused": paused, "call": pendingCall != nil])
        // Revoke the ticket and release held input before any transport write.
        onRequestStop?()
        try pause(reason: "stop")
        pausedTask = nil
        speech = nil
        interruptedSpeechEpoch = nil
        taskText = ""
        completedCommands = 0
        resume()
        let note = "The user pressed Stop. That request is cancelled. Do not continue or repeat it. Wait for a new request. Previous approvals expired."
        try send(["type": "response.item.create", "event_id": UUID().uuidString,
                  "item": ["type": "message", "role": "user",
                           "content": [["type": "input_text", "text": note]]] as Object])
        owed = false
        onAnswer?("Stopped")
    }

    private func stopRequest(_ call: Call) throws {
        guard seen.insert(call.id).inserted else { return }
        log.write("receive", ["type":"stop_request", "call_id":call.id])
        // Revoke the ticket and release held input before any transport write.
        onRequestStop?()
        var result = receipt()
        result["status"] = "stopped"
        result["note"] = "The user stopped this request. Do not continue it. Wait for a new request. Previous approvals expired."
        try pause(reason:"stop")
        pausedTask = nil
        speech = nil
        interruptedSpeechEpoch = nil
        taskText = ""
        completedCommands = 0
        resume()
        try toolOutput(call.id, result)
        owed = false
        onAnswer?("Stopped by request")
    }

    // Candidate names remain unverified for Live. Record these and every
    // unhandled event by name only, including events inside response.event.
    private static let speechMarkers: Set<String> = [
        "input_audio_buffer.speech_started", "session.input_audio_buffer.speech_started",
        "session.speech_started", "session.input_speech_started"
    ]
    private static let terminal: Set<String> = [
        "response.completed", "response.failed", "response.incomplete", "response.cancelled"
    ]
    private static let handled: Set<String> = terminal.union([
        "session.started", "session.delegation.created", "session.input_transcript.delta",
        "session.output_transcript.delta", "response.created", "response.in_progress",
        "response.output_item.done", "response.output_text.done", "response.output_text.delta",
        "response.function_call_arguments.delta", "response.function_call_arguments.done"
    ])

    // Marks heard while no user turn is open, such as the minus of "-5" or the end of an older
    // sentence. Alone they are no request. Words that follow at once take them along.
    private var marks: (text: String, at: ContinuousClock.Instant)?
    private var wordsAt: ContinuousClock.Instant?   // Newest words since the last check began.
    // Returns the delta with its leading marks, or nil while there are only marks.
    private func withMarks(_ delta: String) -> String? {
        let now = clock.now
        func recent(_ at: ContinuousClock.Instant?) -> Bool { at.map { now < $0 + Self.speechQuiet } ?? false }
        let held = recent(marks?.at) ? marks?.text ?? "" : ""
        guard Self.hasWords(delta) else {
            guard hostTurn, !recent(wordsAt) else { return delta }
            marks = (held + delta,now)
            return nil
        }
        marks = nil
        wordsAt = now
        // The end of an older sentence leads nothing. Only a full stop can lead a number, as in ".5".
        let ends = held.allSatisfy { $0.isWhitespace || ".,;:!?…。，！？".contains($0) }
        let decimal = held.trimmingCharacters(in:.whitespaces) == "." && delta.first?.isNumber == true
        return ends && !decimal ? delta : held + delta
    }

    // Live can trail a delegation with punctuation or whitespace.
    nonisolated private static func hasWords(_ delta: String) -> Bool {
        delta.contains { !$0.isWhitespace && !$0.isPunctuation }
    }

    private func observeSpeech(_ type: String, event: Object) throws -> Bool {
        let marker = Self.speechMarkers.contains(type)
        guard marker || type == "session.input_transcript.delta" else { return false }
        spoke = true
        // A check can still be waiting for its answer after its tool has returned.
        // Retire that answer before giving the spoken request a user's authority.
        let checking = hostTurn && !marker && interruptedSpeechEpoch == nil
            && (responseID != nil || !requests.isEmpty)
        // Between a successful edit and the next call a person can already see
        // and correct the draft. Revoke the old response before it opens review.
        // Treat all new words alike. Let the next turn interpret the correction.
        // An early voice acknowledgement can set nextTurn while the desktop
        // response is still owed. Only a result settles that work.
        let betweenActions = progress.acted && completedCommands > 0 && owed && !hearing
            && interruptedSpeechEpoch == nil && (responseID != nil || !requests.isEmpty)
        let working = !paused && (toolOutstanding || checking || betweenActions)
        let delta = marker ? "" : event["delta"] as? String ?? ""
        // An interruption opens its turn below, before its own words are added.
        defer { if !marker { hear(delta) } }
        if marker {
            if let id = event["event_id"] as? String, !seenMarkers.insert(id).inserted { return false }
            if !working { return true }
        } else {
            // A queued or running tool already establishes the handoff,
            // including typed requests and automatic rechecks.
            guard Self.hasWords(delta) else {
                if handoffPending { unhanded = keep(unhanded + delta) }
                return false
            }
            let restored = early != nil
            hearWords(working:working)
            // Idle speech with no response behind it. Live should delegate it. If it does not, Tandem will.
            if !restored, !working, !paused, speech?.settled != false, responseID == nil, requests.announced.isEmpty {
                if !handoffPending { withheldLogged = false }
                voiceUnbacked = true
                unhanded = keep(unhanded + delta)
                armHandoff()
            }
            requests.heardWords()
            guard working else { return false }
        }
        guard onSpeechInterruption?() == true else { return false }
        try pause(reason:"speech")
        resume()
        return false
    }

    private func readEvents(_ queue: AsyncThrowingStream<Received, Error>.Continuation) async {
        defer {
            ended = true
            if watching != nil { endWatch("end"); activeTool?.cancel() }
        }
        do {
            for await data in events {
                guard !closed, !Task.isCancelled else { break }
                guard var outer = try JSONSerialization.jsonObject(with:data) as? Object else { continue }
                var event = outer["type"] as? String == "response.event" ? (outer["event"] as? Object ?? outer) : outer
                let type = event["type"] as? String ?? ""
                if type == "session.input_transcript.delta", let delta = event["delta"] as? String {
                    guard let whole = withMarks(delta) else { spoke = true; continue }
                    if whole != delta { event["delta"] = whole; outer = event }
                }
                if !type.isEmpty && !Self.handled.contains(type) {
                    var metadata: Object = ["type":log.safe(type)]
                    if type == "error", let error = event["error"] as? Object {
                        if let code = error["code"] as? String,
                           code.wholeMatch(of:/[a-zA-Z0-9_]{1,64}/) != nil { metadata["code"] = log.safe(code) }
                        if let message = error["message"] as? String, BackendHistory.exhausted(Failure(message)) {
                            metadata["history_limit"] = true
                        }
                    }
                    log.write("receive",metadata)
                }
                let response = event["response"] as? Object
                let id = response?["id"] as? String ?? event["response_id"] as? String
                    ?? outer["response_id"] as? String
                var spokenDelegation = false
                // Live wraps a serial sequence in response.event. Item and
                // text deltas often omit the ID between created and completed.
                if type == "session.delegation.created" {
                    let delegated = (event["delegation"] as? Object)?["response_id"] as? String
                    let known = delegated.map { requests.matched($0) != nil } ?? false
                    if delegated == nil || delegated == reply?.id { spoke = true }
                    if let delegated, !known, let turn = speech, turn.locked, turn.winner != nil,
                       requests.expectsContinuation {
                        requests.ignore(delegated)
                        logPair(type,delegated,false)
                        retired.insert(delegated)
                        retireResponse(delegated)
                        continue
                    }
                    // Live never delegates a create that follows a tool result.
                    if let delegated, !known, !wordsHeard, requests.onlyContinuations {
                        logPair(type,delegated,false)
                        retireWordless(delegated)
                        continue
                    }
                    let matched = requests.pairDelegation(delegated)
                    logPair(type,delegated,matched)
                    clearHandoff()
                    if !known && !matched {
                        spokenDelegation = true
                        wordsHeard = false
                        early = nil
                        cancelRecovery("delegation")
                    }
                    if let delegated {
                        guard !retired.contains(delegated) else { continue }
                        followUpDuringTool = !matched && toolOutstanding && responseID != delegated
                        selectResponse(delegated)
                    }
                }
                // A displaced create still has to be cancelled when its response appears.
                if type == "response.created" || type == "response.in_progress",
                   let id, retired.contains(id), !requests.claimed(id) {
                    // Attribute the unnamed output that follows, so it is dropped.
                    let unprompted = type == "response.created" && wordless.remove(id) != nil
                    if unprompted {
                        if early == id { early = nil }
                        logPair(type,id,false)
                        retireResponse(id)
                        // The service may not honour the cancel. While this response runs, a
                        // request sent to it can go unanswered. When it ends, that request is
                        // asked again, as for any response that took a create's place.
                        overtaken.insert(id)
                        unasked.insert(id)
                    } else if type == "response.created" { overtaken.insert(id) }
                    if type == "response.created", cancelledResponses.contains(id), speech != nil || unprompted {
                        displaced = responseID
                        responseID = id
                    }
                    continue
                }
                if type == "response.created", let id {
                    // A client create may not have an ID yet at pause time.
                    let new = requests.matched(id) == nil || requests.announced.contains(id)
                    let claimed = requests.claimed(id)
                    let issued = requests.pairResponse(id)
                    // The service is answering a request that followed a tool result. The channel is
                    // ordered, so it has every earlier message. A delegation's claim, or a create
                    // that was collapsed, leaves open which request this answers.
                    if let issued, issued.continuing, !claimed, !requests.ambiguous { reply = (id,issued.serial) }
                    horizon = creates
                    logPair(type,id,requests.matched(id) == true)
                    let running = responseID
                    // Do not retire a spoken delegation that is still waiting its turn.
                    if let next = responseID, requests.announced.contains(next) { responseID = id } else { selectResponse(id) }
                    if let issued {
                        if issued.request != requestRevision { retired.insert(id) }
                        if !requests.isCurrent(issued) { overtaken.insert(id) }
                        if paused || issued.epoch != epoch || retired.contains(id) { retireResponse() }
                    } else if paused { retireResponse() }
                    if !paused, !retired.contains(id), losesTurn(id,issued) {
                        // The losing reply consumed a slot, even if Live merged
                        // the pending continuation into it. Recheck after quiet.
                        if issued != nil { overtaken.insert(id) }
                        retired.insert(id)
                        retireResponse()
                        if let running, running != id, !cancelledResponses.contains(running) {
                            retired.remove(running)
                            displaced = running
                        }
                    }
                    // The turn has its response, however slow. Do not ask again.
                    if new || issued != nil, !paused, !retired.contains(id), !cancelledResponses.contains(id) {
                        silence?.cancel()
                        if quietSpeech != nil { cancelRecovery("response") }
                    }
                } else if type == "response.in_progress", responseID == nil, let id {
                    selectResponse(id)
                    if paused { retireResponse() }
                }
                let startsSpeech = try observeSpeech(type,event:event)
                if Self.speechMarkers.contains(type) {
                    if startsSpeech { queue.yield(Received(outer,epoch:epoch,startsSpeech:true)) }
                    continue
                }
                // A delegated response has been announced and has not begun. Unnamed output until then
                // belongs to the response it displaced, so it cannot act, answer or end in its place.
                if let old = lingering, type.hasPrefix("response.") {
                    if id == nil, responseID.map(requests.announced.contains) == true {
                        if let call = Call(outer), seen.insert(call.id).inserted { try interrupt(call.id,reason:"stale_response") }
                        if Self.terminal.contains(type) { lingering = nil }
                        continue
                    }
                    if id == old && Self.terminal.contains(type) || responseID.map(requests.announced.contains) != true { lingering = nil }
                }
                // Live is serial. Unnamed output before the first response to
                // the words can only be left over from the interrupted one.
                let leftover = id == nil && responseID == nil && speech.map { $0.locked && $0.winner == nil } == true
                    && type.hasPrefix("response.")
                if leftover, Call(outer)?.name != "stop" || speech?.request != nil {
                    if let call = Call(outer), seen.insert(call.id).inserted { try interrupt(call.id,reason:"stale_response") }
                    continue
                }
                if let call = Call(outer), call.name == "stop" {
                    // A locally cancelled but still current response may stop its
                    // own request. A completed or displaced one cannot stop another.
                    // A cancelled watch check has no request of its own. Only the user's words could mean it.
                    if let origin = id ?? responseID, retired.contains(origin) || origin != responseID
                        || hostTurn && !speechPending && cancelledResponses.contains(origin) {
                        if seen.insert(call.id).inserted { try interrupt(call.id,reason:"stale_response") }
                    } else { try stopRequest(call) }
                    continue
                }
                if type.hasPrefix("response.") {
                    let current = id ?? responseID
                    if type == "response.completed", let reply, reply.id == current,
                       !retired.contains(reply.id), !cancelledResponses.contains(reply.id) { answered = reply.serial }
                    if Self.terminal.contains(type), let current {
                        unasked.remove(current)
                        retired.insert(current)
                        requests.end(current)
                        if current == responseID {
                            responseID = displaced.flatMap { retired.contains($0) ? nil : $0 }
                            displaced = nil
                        }
                        if overtaken.remove(current) != nil, responseID == nil, stillUnanswered(requestRevision) {
                            askAgain(after:Self.mergedQuiet,["type":"merged_retry"],note:Self.mergedNote)
                        }
                    }
                    if let current, cancelledResponses.contains(current) {
                        if Self.terminal.contains(type), let usage = response?["usage"] { log.write("receive",["type":type,"usage":usage]) }
                        if let call = Call(outer), seen.insert(call.id).inserted { try interrupt(call.id) }
                        continue
                    }
                }
                if !paused, ["session.delegation.created","response.created","response.in_progress"].contains(type) {
                    onResponseActivity?(true)
                }
                if type == "session.input_transcript.delta",
                   !(event["delta"] as? String ?? "").trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { turnRead = true }
                // A response is serving the words after all.
                if handoffPending, type == "response.created" || type.hasPrefix("response.output_text") || Call(outer) != nil {
                    clearHandoff()
                }
                // Only new user speech extends the quiet period. An ongoing
                // acknowledgement must not postpone the desktop handoff.
                let voice = type == "session.output_transcript.delta"
                if voice, handoffPending { withheld = true }
                // A response for the spoken turn has ended. Its answer is the result from here on.
                if Self.terminal.contains(type) { voiceUnbacked = false }
                // The consumer will reject a call that comes before the new turn,
                // so speech has no work to interrupt.
                if let call = Call(outer), !seen.contains(call.id), !paused, !awaitingTurn || turnRead,
                   call.name == "act" || call.name == "look" {
                    queuedTools.insert(call.id)
                }
                queue.yield(Received(outer,epoch:epoch,horizon:horizon,unbacked:voice && (voiceUnbacked || speechPending),spoken:spokenDelegation))
            }
            queue.finish()
        } catch { queue.finish(throwing:error) }
    }

    public func run(onReady: () async throws -> Void) async throws -> String {
        let (queue, sink) = AsyncThrowingStream<Received, Error>.makeStream()
        let reader = Task { await readEvents(sink) }
        defer {
            reader.cancel()
            silence?.cancel()
            cancelRecovery("end")
            onResponseActivity?(false)
            if !spoke { onDelivered?(answered) }
        }
        // Track ownership in consumer order. The reader may already be on
        // another request when we process the terminal event for this one.
        var replyRevision: Int?
        for try await packet in queue {
            guard !closed else { break }
            let outer = packet.outer
            let event = outer["type"] as? String == "response.event" ? (outer["event"] as? Object ?? outer) : outer
            if let error = event["error"] as? Object {
                throw Failure(log.safe(error["message"] as? String ?? "Live error"))
            }
            if packet.epoch != epoch {
                let speech = interruptedSpeechEpoch == packet.epoch
                if speech, event["type"] as? String == "session.input_transcript.delta",
                   let delta = event["delta"] as? String {
                    // The reader interrupted a queued tool before its original
                    // transcript reached this consumer. Keep the text only.
                    taskText = keep(taskText + delta)
                    pausedTask = log.safe(taskText)
                    hearRequest(delta,new:heard.answered || !Self.hasWords(heard.words))
                }
                if let call = Call(outer), seen.insert(call.id).inserted {
                    try interrupt(call.id,reason:speech ? "speech" : "user_input")
                }
                if let type = event["type"] as? String, Self.terminal.contains(type),
                   let usage = (event["response"] as? Object)?["usage"] {
                    log.write("receive",["type":type,"usage":usage])
                }
                continue
            }
            if packet.startsSpeech {
                delegated = false
                hearing = false
                continue
            }
            if let type = event["type"] as? String,
               type == "response.output_text.done" || type == "response.output_text.delta"
                || type == "response.function_call_arguments.delta" || type == "response.function_call_arguments.done" {
                silence?.cancel()
                if type.hasPrefix("response.output_text"), !paused, !awaitingTurn {
                    takeover = nil
                    typed = nil
                    speech?.settled = true
                }
            }
            if let call = Call(outer) {
                queuedTools.remove(call.id)
                guard !seen.contains(call.id) else { continue }
                silence?.cancel()
                if !paused && !awaitingTurn { hadTool = true }
                if let final = try await handle(call,horizon:packet.horizon) { return final }
                continue
            }
            guard let type = event["type"] as? String else { continue }
            // A connection that starts while the user has control still completes its start:
            // expiry is read, the seed is sent and the app is told. Only the first screenshot waits.
            if type == "session.started", !started, paused {
                try handshake(event)
                try await onReady()
                continue
            }
            if (paused || awaitingTurn) && type != "session.input_transcript.delta" {
                if let type = event["type"] as? String, Self.terminal.contains(type),
                   let usage = (event["response"] as? Object)?["usage"] {
                    log.write("receive",["type":type,"usage":usage])
                }
                // Even a discarded response can have woken video after an
                // interruption. Leave a newer response's idle guard intact.
                if Self.terminal.contains(type), responseID == nil { onResponseActivity?(false) }
                continue
            }
            switch type {
            case "response.created":
                replyRevision = requestRevision
            case "session.started" where !started:
                try handshake(event)
                // Capture.start has already waited for the first complete frame.
                try await picture(initial:initialFrameReady)
                try await onReady()
            case "session.delegation.created":
                // The request's number, the live revision and a standing No move together, once.
                // The next risky action needs its own review.
                if packet.spoken, splitHeard(), !paused {
                    // After a refusal the next action must use only the new
                    // words. Otherwise keep the existing two-burst transcript.
                    if refusedCurrent {
                        speechFragment = heard.words
                        taskText = speechFragment
                    }
                    requests.beginRequest()
                    onNewRequest?()
                }
                // A follow-up delegation may precede its transcript.
                delegated = !nextTurn && !speechFragment.isEmpty
                hearing = false
            case "session.input_transcript.delta", "session.output_transcript.delta":
                let delta = event["delta"] as? String ?? ""
                // Punctuation trailing an earlier utterance cannot turn a watch into a request.
                if hostTurn && type == "session.input_transcript.delta" && !Self.hasWords(delta) { continue }
                if delegated && type == "session.input_transcript.delta" {
                    // The consumer may have finished the act by now. Preserve
                    // the request without changing the phase or issuing a turn.
                    if !speechFragment.isEmpty || taskText.isEmpty {
                        speechFragment = keep(speechFragment + delta)
                        taskText = speechFragment
                    }
                    heard.tail = Self.shorten(heard.tail + delta,to:Self.copyLimit).text
                    reportHeard()
                } else if type == "session.input_transcript.delta", !delta.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                    if paused {
                        guard onResumeSpeech?() == true else { continue }
                        foldUnsent()
                    }
                    let followUp = interruptedSpeechEpoch != nil
                    hearRequest(delta,new:followUp || !hearing || !spoken.isEmpty)
                    if followUp {
                        interruptedSpeechEpoch = nil
                        speechFragment = hostTurn ? "" : taskText
                        if speechFragment.last?.isWhitespace == false,
                           delta.first?.isLetter == true || delta.first?.isNumber == true {
                            speechFragment += " "
                        }
                        hearing = true
                    } else if !hearing || !spoken.isEmpty {
                        spoken = ""
                        hearing = true
                        speechFragment = ""
                        requests.beginRequest()
                        completedCommands = 0
                    }
                    awaitingTurn = false
                    speechFragment = keep(speechFragment + delta)
                    taskText = speechFragment
                    hostTurn = false
                    owed = true
                    onSpeech?()
                    if nextTurn {
                        nextTurn = false
                        if followUp { _ = chargeCall() } else { requestCalls = 0; stalledWindows = 0 }
                        let turn = epoch
                        do {
                            // Live delegates speech itself. The frame supplies context only.
                            try await picture()
                            try checkTurn(turn)
                        } catch where epoch != turn && !closed { continue }
                    }
                } else if type == "session.input_transcript.delta", hearing {
                    speechFragment = keep(speechFragment + delta)
                    // A space can arrive by itself between words. Keep it for the next fragment.
                    heard.words = Self.shorten(heard.words + delta,to:Self.copyLimit).text
                } else if type == "session.output_transcript.delta", hearing {
                    // Live can answer directly, without creating a backend response.
                    interruptedSpeechEpoch = nil
                    spoken += delta
                    if packet.unbacked {
                        // No finished work stands behind this reply, so it is not shown as a result.
                        if !withheldLogged { log.write("local",["type":"voice_reply_withheld"]) }
                        withheldLogged = true
                    } else { owed = false; onVoiceReply?(log.safe(spoken)) }
                    nextTurn = true
                }
                log.write("receive", ["type": type, "delta": delta])
            case "response.output_text.done":
                answer = event["text"] as? String
                log.write("receive", ["type": type, "text": answer ?? ""])
            case "response.completed", "response.failed", "response.incomplete", "response.cancelled":
                let response = event["response"] as? Object
                log.write("receive", ["type": type, "usage": response?["usage"] ?? Object()])
                guard type == "response.completed" else { throw Failure(type) }
                let owner = replyRevision
                replyRevision = nil
                if !hadTool, hearing, let owner, owner != requestRevision {
                    // The next utterance has already started. Closing the old
                    // answer here would drop its first words (including "do not").
                    if responseID == nil { onResponseActivity?(false) }
                    answer = nil
                    continue
                }
                if !hadTool {
                    if speech?.locked == true, speech?.winner != nil {
                        requests.collapse(through:packet.horizon)
                    } else {
                        requests.acceptReply(through:packet.horizon)
                    }
                    // The reader may already have selected the next response.
                    if responseID == nil { onResponseActivity?(false) }
                    delegated = false
                    hearing = false
                    nextTurn = true
                    // After renewal the peer may have no local words for the
                    // cancelled request. Its final answer must leave overlapping
                    // speech for the next independent delegation to claim.
                    if !refusedCurrent { claimHeard() }
                    heard.answered = true
                    // Saying nothing is an answer to speech. Do not ask again.
                    if speech?.settled == false, speech?.winner != nil {
                        silence?.cancel()
                        takeover = nil
                        speech?.settled = true
                    }
                }
                if !hadTool, let answer {
                    // A declined review is an outcome Tandem already knows, so the answer ends the
                    // turn. An action that did run in this request still gets its check.
                    let declined = !hostTurn && refusedCurrent
                    // A typed follow-up can receive a successful response with
                    // a blank text item. Only retry an unanswered, tool-free turn.
                    // Leave silent watch checks and voice handoffs alone.
                    let blank = typedRevision == requestRevision && owed && !hostTurn && !declined &&
                        !withheldCurrent && !progress.acted && requestCalls == 0 &&
                        answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
                    let check: String?
                    if !hostTurn && withheldCurrent {
                        let reason: String = invalidReviewMessage ?? "The action had no task and was withheld. It did not run."
                        check = reason
                    } else if blank {
                        check = "The reply was empty. Answer the user's question from existing evidence. Do not repeat any actions."
                    } else {
                        check = progress.problem
                    }
                    if !nudged, !(declined && !progress.acted), let problem = check, pendingQuestion == nil {
                        log.write("local", ["type":"completion_rejected", "reason":problem])
                        nudged = true
                        try text("Completion check: " + problem)
                    } else if let onAnswer {
                        nudged = false
                        progress = Progress()
                        repetitions = Repetitions()
                        interruptedSpeechEpoch = nil
                        owed = false
                        answeredDeclined = declined
                        answeredWithheld = !hostTurn && withheldCurrent
                        defer { answeredDeclined = false; answeredWithheld = false }
                        onAnswer(blank ? "I didn’t get an answer to that question." : log.safe(answer))
                    } else { return log.safe(answer) }
                }
                hadTool = false
                answer = nil
            default: break
            }
        }
        throw Failure(Self.closedMessage)
    }
}
