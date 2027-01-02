import CryptoKit
import Foundation
import TandemCore
import TandemInput

public struct Repetitions {
    private var previous: [Command?] = []
    private var unchanged = 0
    private var last: Int?
    private(set) var count = 0
    private(set) var screenChanged: Bool?
    public init() {}

    public mutating func record(_ commands: [Command?]?, screen: Int) -> Bool {
        screenChanged = last.map { $0 != screen }
        last = screen
        if screenChanged != false { unchanged = 0 }
        guard let commands, !commands.isEmpty else { return false }
        if commands != previous { count = 0; unchanged = 0 }
        previous = commands
        count += 1
        if screenChanged == false { unchanged += 1 }
        return unchanged >= 3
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
    package var afterAction: (() async throws -> Bool)?
    // Gets a still if the newest picture is older than Tandem's last input or the Mac's waking.
    package var catchUp: (() async throws -> Void)?
    // Why a picture is missing while the session can go on. Nil if the error ends it.
    package var missingPicture: ((Error) -> String?)?
    // The first picture and a watch result skip settling.
    private var progress = Progress()
    private var nextTurn = false
    private var nudged = false
    package var clock: any SessionClock = SystemSessionClock()
    private let silenceDelay: Duration
    private var silence: Task<Void, Never>?
    private var seen = Set<String>()   // Deduplicate for the whole connection.
    private var requestCalls = 0
    private var repetitions = Repetitions()
    private var inputsSinceChange = 0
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
    public var onActEnd: (() -> Void)?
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
    // Every picture sent since the last takeover, stop or typed request. Each may be acted on.
    // creates: the newest request already sent when that picture was.
    private var pictures = [(id: String, creates: Int)]()
    // A restored response answered this picture. The service may still answer it a second time.
    private var restored: (response: String, frame: String)?
    private var secondAnswer: String?   // That second answer's call.
    private var taskText = ""
    private var pausedTask: String?
    private var pausedOpen = false       // It had no answer yet.
    private var cutResponse = false      // The pause left a response unused.
    // Typed requests no turn has carried yet, oldest first. Each goes out once, whole, as its own message.
    private var unsent = [(revision: Int, text: String)]()
    private var deferredInitialFrame = false
    private var takeover: Object?   // Repeated by a silence retry until the model responds.
    // Experiment. Without it, look ignores change_ms.
    // It takes the time limit and the frame that may serve as the baseline.
    package var observe: ((Int, String?) async throws -> ScreenChange)?
    private var watching: (call: String, start: ContinuousClock.Instant)?
    // The app saw the screen settle on a change after the last screenshot.
    package var changedSinceShot = false
    private var settledFrame: String?  // The last frame, if settled and nothing has happened since.
    private var ended = false          // No more events will arrive.
    // What Tandem sent of a type command that physical input interrupted. It
    // expires with the takeover note. The log receives only the count.
    package var interruptedText: () -> String = { "" }
    private typealias Typed = (count: Int, text: String)
    private var typed: Typed?
    // The receipt for a partial watch edit belongs only to the same goals and revisions.
    private var watchKeys = [String:Int]()
    private var interruptedWatch: (keys:[String:Int], typed:Typed)?
    // Words that interrupted a tool. The service may never delegate them, so
    // Tandem asks once they stop. Fragments within one utterance are logged up
    // to 1.03 seconds apart, and nothing marks its end.
    private struct Speech {
        let posted: Int
        let cut: Bool              // An action was running when the user took the Mac.
        var goal: String?          // The request it interrupted.
        var words = ""
        var complete = false       // The words are no longer partial.
        var waiting = true         // A recovery may still be sent.
        var settled = false        // The model has acted on it or answered.
        var request: Int?          // Newest create that carried the words.
        var winner: String?        // First response of this turn. Others are retired
        var locked = true          // until new words are heard.
        var pending: Bool { !settled && LiveBrain.hasWords(words) }
    }
    private static let speechQuiet = Duration.seconds(2)
    // A spoken request that Live answered itself, or ignored, without handing it to the
    // desktop assistant. Nothing was done for it. Once the user has
    // been quiet this long, Tandem hands the words over itself, once.
    package static let handoffQuiet = Duration.seconds(4)
    private var unhanded = ""
    // Words after an app receipt can overlap the answer about that receipt.
    // Keep them until a fresh delegation, replacement or quiet handoff.
    private var appReceipt = false
    private var afterReceipt = false
    // The waiting words were said over running work. Its next result carries them.
    private var overWork = false
    package private(set) var unservedSpeech = ""

    private var toldWords = ""    // Already the latest request of the rebuilt conversation.
    private var restoring = false // They wait for the usual quiet. The rest of the same request can follow.
    package func restoreSpeech(_ words: String) {
        guard !words.isEmpty, idle || paused && !closed, !owed else { return }
        since.hear(words,words:true)
        heardCount = since.count
        heardTotal = since.total
        heard.last = heardCount
        since.tell(written:true)
        since.ask()                         // The connection that heard them ended before their answer.
        toldWords = words
        guard !paused else { return }       // The end of the pause hands them over.
        unhanded = words
        afterReceipt = true
        restoring = true
        voiceUnbacked = true
        armHandoff()
    }
    private var handoff: Task<Void, Never>?
    // A mute or delegation can cancel a handoff while its first
    // words are still queued behind a screen sample.
    private var handoffRevision = 0
    // The reader may have the suffix while the consumer is still
    // waiting for a screenshot with the first words.
    private weak var pendingCompletion: Received?
    // A fallback create has no reply ID yet. New speech can win the
    // delegation race, so the next answer may belong to either turn.
    private var handoffOwner: (epoch: Int, turn: Int)?
    // The answer being reported is an earlier request's. The user has started to say the next one.
    private var answersEarlier = false
    // The create that handed words over, and the delegation that seemed to be for it. Live can also
    // delegate the same words late by itself. One of the two responses serves them.
    private var handoffCreate: Int?
    private var handedTo: String?
    package var ambiguousHandoffAnswer: Bool {
        if answersEarlier { return true }
        guard let owner = handoffOwner else { return false }
        return owner.epoch == epoch && owner.turn != heard.turn
    }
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
        var last = 0           // The number of its newest word.
        // A response that had all of it has finished, or the user stopped it. Nothing else ends a request:
        // a takeover, a drop or a response that had only its start leaves it open for the rest.
        var ended = false
        var end = ""           // How, for the request after it.
        var apart = false      // The tail follows a finished app operation, so it is a request of its own.
        var before = ""        // The spoken request before this one.
        var beforeEnd = ""
        static let answered = "That was answered.", silent = "The response to it ended without an answer.", stopped = "The user stopped it."
        static let ends = [answered,silent,stopped,"The assistant stopped it.","The assistant has answered since."]
    }
    private var heard = Heard()
    // The newest word and the newest piece of transcript that the consumer has read.
    private var heardCount = 0, heardTotal = 0
    // The request that the newest words belong to, whole, with the words that wait behind a running call.
    private var spokenRequest: Heard {
        var request = heard
        let own = heard.apart || reviewInterrupted, late = (heard.ended && !own ? "" : heard.tail) + since.after(heardTotal)
        if Self.hasWords(late), Self.hasWords(heard.words), heard.ended || own {
            request = Heard(turn:heard.turn,words:late,before:heard.words + (own ? "" : heard.tail),beforeEnd:heard.end)
        } else { request.words += heard.ended && !own ? heard.tail : late }
        request.tail = ""
        request.apart = false
        return request
    }
    // A new connection goes on with the record of the last one.
    package func inheritRequest(from old: LiveBrain) {
        heard = old.spokenRequest
        heard.turn = 0
        heard.last = 0
    }
    package var pendingTranscript: Bool { Self.hasWords(heard.tail) }
    private var reviewInterrupted: Bool {
        refusedCurrent || (withheldCurrent && invalidReview == .countdown)
    }
    // The turn's number on this connection and its words so far.
    package var onSpokenRequest: ((Int, String) -> Void)?
    private func hearRequest(_ delta: String, new: Bool) {
        if new { heard = Heard(turn:heard.turn + 1,before:heard.words + heard.tail,beforeEnd:heard.end) }
        heard.last = heardCount
        if Self.hasWords(heard.tail) { heard.tail = Self.shorten(heard.tail + delta,to:Self.copyLimit).text }
        else { heard.words = Self.shorten(heard.words + delta,to:Self.copyLimit).text }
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
    // The model has words that were said during a check of the app's own. From here on this is the
    // user's request, and the check is owed again. Work that is running goes on.
    private func claimCheck() {
        guard hostTurn, !paused else { return }
        splitHeard()
        guard Self.hasWords(heard.words) else { return }
        speechFragment = heard.words
        taskText = speechFragment
        hostTurn = false
        owed = true
        // The reply that follows an open result still serves the conversation.
        requests.beginRequest(keepingContinuations:true)
        onNewRequest?()
    }
    // Spoken while a typed request or a watch check was running, and never handed over.
    private func claimHeard() { if !Self.hasWords(heard.words) { splitHeard() } }
    private var speech: Speech?
    private var quietSpeech: Task<Void, Never>?
    private var confirming = false
    private var displaced: String?   // Still running behind a retired response.
    package var speechPending: Bool { speech?.pending == true }
    private var queuedTools = [(id: String, commands: Int)]()   // Accepted and not started, oldest first.
    package var onResponseActivity: ((Bool) -> Void)?
    private var followUpDuringTool = false
    private var toolOutstanding: Bool { pendingCall != nil || !queuedTools.isEmpty }
    // The model has the turn and no call is queued or running.
    package var betweenCalls: Bool { !closed && !ended && !paused && !awaitingTurn && !toolOutstanding && activeTool == nil }
    private var delegated = false
    private var seenMarkers = Set<String>()
    private var speechFragment = ""
    private var overWorkNow = false          // The event being read is words said over running work.
    private var servedNow = false            // It is the first words of a delegation that came before them.
    // Live made this response from the user's voice and it has not said anything yet. The text of
    // that speech can still be arriving.
    private var trailing = false, trailed = 0
    private var replyOwn = false            // Tandem asked for the newest response.
    private var callOfCheck = false
    private var checkReply: String?         // This response may be the late reply of a check. It cannot act on the task list as the user.
    private var replyKnew = 0                // Words the model had been given for the newest response.
    private var userFrom = 0                 // The first words of the user's said during the last check.
    private var completedCommands = 0
    package private(set) var pendingCall: String?
    package private(set) var executingCall: String?     // Fixed when its execution starts.
    private var commandsAtStart = 0
    private var activeTool: Task<String?,Error>?
    // Result counters are sampled synchronously before a cancelled task unwinds.
    public var postingCounts: () -> (characters:Int,events:Int) = { (0,0) }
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
    // Still open when Live made a response from newer words. Calls it has not sent by then belong to
    // the new one. An answer to the words before them is still the user's.
    private var outrun = Set<String>()
    private func receipt() -> Object {
        let now = postingCounts()
        return ["posted_characters": now.characters - baseline.characters,
                "posted_events": now.events - baseline.events,
                "screen_checked":false,
                "note":"posted_characters and posted_events count the input sent for this tool. completed_before_call counts successful commands in earlier batches. No screenshot has been taken since."]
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
    private var answered: Int?, spoke = false
    private var wordsHeard = false            // Since the last spoken turn, recovery or typed request.
    private var wordless = Set<String>()      // Delegated with nothing said and nothing asked.
    private var early: String?                // The newest of them, until its response begins.
    private var pausedDelegation: (id: String, recheck: Int?)?
    private var overtaken = Set<String>()     // Began for a request that a newer one had replaced.
    private var cancelledResponses = Set<String>()
    private var cancelledAt: ContinuousClock.Instant?
    // What last took the turn from the model, and the responses that ended because of it.
    // Any other dropped response was replaced, and no one touched the Mac.
    private var pauseReason = "user_input"
    private var cutOff = [String:String]()
    private var mispaired: String?   // Dropped only because an older request was still first in line.
    var onResponseRetired: ((String) -> Void)?
    public var currentRequest: String { log.safe(taskText) }

    @discardableResult public func pause(reason: String = "user_input") throws -> String {
        if reason == "stop" { deferredInitialFrame = false; unsent = [] }
        guard !closed, !paused else { return pausedTask ?? "" }
        claimHeard()
        deferredInitialFrame = false
        // Waiting words go with the note after a takeover. All others go with the next frame.
        if activeTool != nil, reason != "user_input" || !handoffPending { since.carry(after:callHeard) }
        cancelRecovery(reason)
        endWatch(reason)
        settledFrame = nil
        cutResponse = cutResponse || !hostTurn && (requests.hasCurrent || responseID.map(cancelledResponses.contains) == false)
        requests.interrupt()
        withdrawCreate()
        pausedDelegation = nil
        paused = true
        if reason == "user_input" { conversation?.event("The user used the mouse or keyboard. Tandem paused and gave up control.") }
        pauseReason = reason
        awaitingTurn = true
        turnRead = false
        silence?.cancel()
        latestFrame = nil
        pictures = []   // Spoken words never come here, so they do not age a picture.
        takeover = nil
        if reason != "user_input" { typed = nil }
        else if pendingCall != nil, postingCounts().characters > baseline.characters {
            let text = interruptedText()
            typed = text.isEmpty ? nil : (text.count,text)
        }
        early = nil
        delegated = false
        queuedTools.removeAll()
        onResponseActivity?(false)
        followUpDuringTool = false
        if pausedTask == nil { pausedOpen = requestOpen; pausedTask = (speechPending ? speech?.goal : nil) ?? log.safe(taskText) }
        if speechPending || speech?.settled == true {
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
        progress.reset()
        activeTool?.cancel()
        retireResponse()
        for id in requests.announced { retireResponse(id) }
        cutAction = pendingCall != nil
        if let id = pendingCall { try interrupt(id,reason:reason) }
        try answerStops()
        return pausedTask ?? ""
    }

    public func resume() {
        guard paused, !closed else { return }
        paused = false
        // A physical interruption is not a new user request. Keep its tool budget.
        armRecovery()   // An immediate recheck carries the words first and ends this wait.
        handUnserved()  // Without a recheck they still get their request.
    }

    public func reassess() async throws {
        guard !closed, !paused, awaitingTurn else { return }
        defer { handUnserved() }     // Said while the user had the Mac.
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
        try chargeCall()
        let turn = epoch
        // Waiting words that no response was ever given are a request that goes out here for the first time.
        let again = !Self.hasWords(since.fresh) || since.discarded
        // The note with this picture carries every word so far, so no result repeats them as new.
        let heard = !hostTurn && Self.hasWords(since.fresh) ? since.count : nil
        if heard != nil, speech?.settled != false { taskText = wholeRequest(since.unserved).words.trimmingCharacters(in:.whitespacesAndNewlines) }
        try await picture()
        try checkTurn(turn)
        guard awaitingTurn else { return }     // The words went out another way while the picture was taken.
        if let heard { since.tell(through:heard,written:true) }
        awaitingTurn = false
        nextTurn = false
        clearHandoff()     // This request carries the words. What it misses is handed over after its answer.
        for request in unsent { try message(request.text) }
        if !hostTurn {
            owed = true                  // Also on a connection that began under the user's hands.
            if cutResponse && again { markResent() }
        }
        cutResponse = false
        try requestAfterResult("quiet",continuing:false)
        pausedDelegation?.recheck = creates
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

    private func clearHandoff() {
        afterReceipt = false
        restoring = false
        overWork = false
        unhanded = ""
        withheld = false
        handoffRevision += 1
        handoff?.cancel()
        handoff = nil
    }
    private var freeForHandoff: Bool {
        // A retired response may never end, so it cannot keep the words waiting.
        pendingCompletion == nil && responseID.map(cancelledResponses.contains) != false
            && requests.announced.isSubset(of:cancelledResponses) && !toolOutstanding && activeTool == nil
    }
    private func armHandoff() {
        handoff?.cancel()
        let deadline = clock.now + Self.handoffQuiet
        handoff = Task { [weak self, clock] in
            // A still screen takes three 100 ms sample intervals. Only start
            // observing early. The user's quiet window stays intact.
            do { try await clock.sleep(until:deadline - .milliseconds(300)) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.handOver(after:deadline)
        }
    }
    private func handOver(after deadline: ContinuousClock.Instant) async {
        guard !closed, !paused, handoffPending else { return }
        let turn = epoch
        do {
            if !freeForHandoff { try await clock.sleep(until:deadline) }
            try Task.checkCancellation()
            // The quiet interval already elapsed while the older answer was
            // closing. Only wait for its release. New input cancels this task.
            while afterReceipt && !freeForHandoff {
                try await clock.sleep(until:clock.now + .milliseconds(100))
                try Task.checkCancellation()
            }
            guard freeForHandoff else { armHandoff(); return }
            // Keep the request pending while sampling. Words rearm the
            // timer. A delegation, replacement or takeover cancels it.
            var start = clock.now
            var stable = try await settle()
            try Task.checkCancellation()
            if clock.now < deadline {
                // A change can shorten the sampling cadence. Don't reuse
                // a stability result that predates the deadline.
                try await clock.sleep(until:deadline)
                try Task.checkCancellation()
                guard freeForHandoff else { armHandoff(); return }
                start = clock.now
                stable = try await settle()
            }
            try Task.checkCancellation()
            try checkTurn(turn)
            guard freeForHandoff else { armHandoff(); return }
            let fresh = since.fresh.trimmingCharacters(in:.whitespacesAndNewlines), direct = withheld
            let again = since.discarded
            let overlap = afterReceipt && !restoring || overWork
            claimCheck()
            let (request,new) = wholeRequest(Self.hasWords(since.unserved) ? since.unserved : unhanded)
            let words = request.trimmingCharacters(in:.whitespacesAndNewlines), before = earlierRequest(heard)
            let had = words.hasSuffix(fresh) ? words.dropLast(fresh.count).trimmingCharacters(in:.whitespacesAndNewlines) : ""
            if new {
                requests.beginRequest(keepingAll:true)     // What was asked for before them is still answered.
                onNewRequest?()
            }
            if again { markResent() }
            cutResponse = false
            heard.ended = false
            let spokenTurn = heard.turn
            handoff = nil
            clearHandoff()
            hostTurn = false
            owed = true
            wordsHeard = false
            early = nil
            delegated = false
            hearing = false
            nextTurn = false
            taskText = words
            requestCalls = 0
            completedCommands = 0
            try sendPicture(stable:stable)
            awaitingTurn = false
            log.write("local",["type":"voice_handoff","direct_reply":direct,"characters":words.count,
                               "quiet_ms":Int(Self.handoffQuiet / .milliseconds(1)),
                               "sampling_ms":Int((clock.now - start) / .milliseconds(1)),
                               "overlap_ms":Int(max(.zero,deadline - start) / .milliseconds(1))])
            var note = "The user said this aloud. The voice service did not pass it on, and no work has run for it."
            if overlap {
                note = "The user said this aloud while an earlier request was finishing. No assistant has responded to it yet."
            }
            // Part of the request was served before. The record says what came of it.
            let past = try outcome()
            if Self.hasWords(had) {
                note = "The user said this aloud. Earlier responses had only its start: “\(log.safe(had))”. No response has had the rest."
            } else if !past.isEmpty { note = "The user said this aloud. No response has had it yet." }
            if !past.isEmpty { note += "\n" + past }
            if direct { note += " The voice replied on its own, with no desktop work behind it." }
            // A rebuilt conversation already ends with these words.
            let told = words == toldWords.trimmingCharacters(in:.whitespacesAndNewlines)
            toldWords = ""
            since.tell(written:true)
            if let before { note += "\n" + before }
            if told {
                note = Self.hasWords(had) || !past.isEmpty ? note.replacingOccurrences(of:"The user said this aloud",with:"The latest request above was said aloud")
                    : "The latest request above was said aloud. No assistant has responded to it yet."
            }
            try text(told ? note : note + "\nThe user's words: " + words)
            handoffOwner = (turn,spokenTurn)
            handoffCreate = creates
            handedTo = nil
        } catch where Task.isCancelled || turn != epoch { return }
        catch {
            log.write("local",["type":"voice_handoff_failed","reason":log.safe(String(describing:error))])
            close()
        }
    }

    // Returns whether words were waiting to be sent.
    @discardableResult package func cancelRecovery(_ reason: String) -> Bool {
        // The user's hands only delay words that no request has carried yet.
        let delayed = reason == "user_input"
        if delayed, handoffPending, !speechPending {
            speech = Speech(posted:pendingCall == nil ? 0 : postingCounts().characters - baseline.characters,cut:pendingCall != nil,goal:log.safe(taskText),words:recordedRequest(unhanded))
        }
        if reason == "end" { keepUnserved() }
        appReceipt = false
        clearHandoff()
        if !delayed { speech?.waiting = false }
        guard let task = quietSpeech else { return false }
        task.cancel()
        quietSpeech = nil
        log.write("local",["type":"speech_recovery","state":"cancelled","reason":reason])
        return true
    }

    // What became of the newest request, for a text that repeats it. What does not fit goes ahead in a message of its own.
    private func outcome(limit: Int = Conversation.messageBytes / 2) throws -> String {
        guard let parts = conversation?.outcome(), !parts.isEmpty else { return "" }
        if parts.reduce(0,{ $0 + Conversation.size($1) + 2 }) <= limit { return parts.joined(separator:"\n") }
        for part in Conversation.messages(parts) { try message(part.joined(separator:"\n")) }
        return "The message before this tells what ran, was answered or was stopped since the request began."
    }
    // The request before this one, and what became of it.
    private func earlierRequest(_ heard: Heard) -> String? {
        let said = heard.before.trimmingCharacters(in:.whitespacesAndNewlines)
        guard Self.hasWords(said) else { return nil }
        var end = conversation?.outcomeInShort(of:log.safe(said),open:heard.beforeEnd.isEmpty) ?? ""
        // An answer can be recorded after the next words have begun.
        if !heard.beforeEnd.isEmpty, !Heard.ends.contains(where:end.hasSuffix) { end += (end.isEmpty ? "" : " ") + heard.beforeEnd }
        return log.safe("Just before, the user said: \"\(said)\"." + (end.isEmpty ? "" : " " + end))
    }

    // The one place that decides about words nothing has answered. It runs when a response or a pause
    // has ended. With nothing open or asked for, those words are handed over once, after the usual
    // quiet, unless Live delegates them first. It ends no response, card or act.
    private func handUnserved() {
        if handoffPending, !Self.hasWords(since.fresh) { clearHandoff() }
        // A cancelled response may never end, so it cannot keep the words.
        guard !closed, !paused, !handoffPending, speech?.waiting != true, responseID.map(cancelledResponses.contains) != false,
              requests.announced.isSubset(of:cancelledResponses), !requests.hasCurrent,
              !toolOutstanding, activeTool == nil, Self.hasWords(since.fresh) else { return }
        withheldLogged = false
        voiceUnbacked = true
        unhanded = keep(since.unserved)
        armHandoff()
    }

    // The same for a takeover note, which only reads the record. The reader can be ahead of it.
    private func recordedRequest(_ waiting: String) -> String {
        func plain(_ text: String) -> String { text.trimmingCharacters(in:.whitespacesAndNewlines) }
        let unserved = Self.hasWords(since.unserved) ? since.unserved : waiting, whole = spokenRequest.words
        return keep(plain(whole).hasSuffix(plain(unserved)) ? whole : unserved)
    }

    // The recorded request that the unanswered words belong to, from its first word, and whether it
    // is new. It is never a fragment: "Do not" and "move this note." are one request.
    private func wholeRequest(_ unserved: String) -> (words: String, new: Bool) {
        func plain(_ text: String) -> String { text.trimmingCharacters(in:.whitespacesAndNewlines) }
        heardCount = since.count
        heardTotal = since.total
        // A finished app operation, a refusal or a typed request ended the one before.
        var split = (!Self.hasWords(heard.words) || heard.apart || reviewInterrupted) && splitHeard()
        if Self.hasWords(heard.tail) {
            heard.words = Self.shorten(heard.words + heard.tail,to:Self.copyLimit).text
            heard.tail = ""
            reportHeard()
            split = true
        }
        let whole = plain(heard.words), rest = plain(unserved)
        if whole.hasSuffix(rest) { return (heard.words,split) }
        // The record began after a voice reply in the middle of them. It gets all of them.
        if Self.hasWords(whole), rest.hasSuffix(whole) { heard.words = keep(unserved); reportHeard(); return (heard.words,true) }
        hearRequest(keep(unserved),new:true)
        return (heard.words,true)
    }

    // Words that no response has answered. The rebuilt conversation ends with them, once.
    private func keepUnserved() {
        guard !closed, unservedSpeech.isEmpty, Self.hasWords(since.fresh) else { return }
        unservedSpeech = wholeRequest(since.unserved).words
    }

    private func hear(_ delta: String) {
        guard let heard = speech?.words else { return }
        let words = Self.hasWords(delta)
        if words && (speech?.request != nil || speech?.winner != nil) { speech?.locked = false }
        guard speech?.settled == false, words || speechPending else { return }
        speech?.words = keep(heard + delta)
        guard words, speech?.waiting == true else { return }
        if quietSpeech == nil { log.write("local",["type":"speech_recovery","state":"armed"]) }
        armRecovery()
    }

    private func armRecovery() {
        guard speech?.waiting == true, speechPending else { return }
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
        // The words closed the card, but its review has not returned yet.
        guard !confirming else { quietSpeech = nil; armRecovery(); return }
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
        // Words interrupt nothing. This note exists because the user then used the Mac.
        var state = speech.cut ? "The user spoke, then used the Mac, and the action was interrupted. Characters posted: \(speech.posted). "
            : "The user spoke, then used the Mac. No action was running. "
        if !words.isEmpty { state += "The user's new request\(speech.complete ? "" : " so far"), in their words: “\(words)” " }
        return ["previous_request":speech.goal == words ? "" : (speech.goal ?? ""), "posted_characters":speech.posted,
                "current_request":(speech.complete ? words : log.safe(taskText)), "state":state]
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
    static let copyLimit = typedLimit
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

    // Every 48 tool calls the model is told how much the request has used. Work carries on.
    static let callWindow = 48
    // A command-line run has nobody to press Stop, so it ends here. A request in the app has no limit.
    static let harnessCallLimit = 3 * callWindow

    // A history rollover continues the same request. Carry only accounting,
    // never a frame, a command, user content or approval.
    package func inheritCallBudget(from previous: LiveBrain) {
        requestCalls = previous.requestCalls
        checkpointDue = previous.checkpointDue
    }

    // What reviewed actions did is still true on the next connection.
    package func inheritReviewed(from previous: LiveBrain) {
        progress.reviewed = previous.progress.reviewed
        progress.reviewed.carry(from:previous.requestRevision,to:requestRevision)
    }

    private var checkpointDue = false
    public private(set) var checkpoints = 0
    private func chargeCall() throws {
        if onAnswer == nil, requestCalls >= Self.harnessCallLimit { throw SessionIssue.toolLimit }
        if requestCalls > 0 && requestCalls.isMultiple(of:Self.callWindow) {
            checkpoints += 1
            checkpointDue = true
            log.write("local",["type":"checkpoint","count":checkpoints])
        }
        requestCalls += 1
    }
    static let checkpointNote = "Checkpoint: this request has used another 48 tool calls."

    // Live rejects response.cancel. Keep consuming the stream and ignore stale
    // actions and replies by response ID, even after the next turn starts.
    private func retireResponse(_ named: String? = nil) {
        guard let id = named ?? responseID, cancelledResponses.insert(id).inserted else { return }
        cancelledAt = clock.now
        if paused { cutOff[id] = pauseReason }
        log.write("local",["type":"response_retired","response_tag":Self.tag(id)])
        onResponseRetired?(id)
    }

    // Return one terminal result, without capturing the user's desktop or
    // scheduling another response. A partial command may already have posted.
    private func interrupt(_ id: String, reason: String, releasing: Bool = true) throws {
        var result = receipt()
        let pending = pendingCall == id
        if pending { pendingCall = nil }
        else { result["posted_characters"] = 0; result["posted_events"] = 0 }
        result["status"] = "interrupted"
        result["reason"] = reason
        // The executor may still be unwinding. Only prior returned batches
        // have a known command count. Posted inputs are local to this call.
        if pending { result["completed_before_call"] = commandsAtStart }
        try toolOutput(id, result)
        log.write("local",["type":"interrupted_call","call_id":id,"reason":reason])
        if releasing { try releaseCreate() }
    }

    private func toolOutput(_ id: String, _ result: Object) throws {
        let label = String(decoding:try JSONSerialization.data(withJSONObject:result),as:UTF8.self)
        let item: Object = ["type":"function_call_output","call_id":id,
                            "output":[["type":"input_text","text":label]]]
        try send(["type":"response.item.create","event_id":UUID().uuidString,"item":item])
    }

    // The event reader runs while a suspended tool owns the consumer. Revoke
    // its authority immediately and retain the failure for the renewal loop.
    private var terminalFailure: Error?
    private func revokeTransport(_ error: Error) {
        guard !closed, terminalFailure == nil else { return }
        terminalFailure = error
        activeTool?.cancel()
    }

    private func checkTurn(_ turn: Int) throws {
        if let terminalFailure { throw terminalFailure }
        if transport.link == .down { throw Failure(Self.closedMessage) }
        guard !closed, !paused, turn == epoch else { throw InputFailure.interrupted }
    }

    public func submit(_ request: String) async throws {
        guard request.count <= Self.typedLimit else { throw SessionIssue.requestTooLong }
        owed = true
        hostTurn = false
        let turn = epoch
        try checkTurn(turn)
        if overWork { since.carry(after:callHeard) }
        since.close()
        cancelRecovery("typed")
        handoffOwner = nil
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
        checkpointDue = false
        nextTurn = false
        hearing = false
        pictures = []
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
    public var link: TransportLink { transport.link }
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
    // A card that was open does not come back. The model may propose its action again.
    package var needsContinuation: Bool { !hostTurn && !paused && !refusedCurrent && owed && silentRevision != requestRevision }
    package func stillOwed() { owed = true }
    // The newest request has no answer yet, or has words that no response had. Readable after the connection ends.
    package var requestOpen: Bool { owed && silentRevision != requestRevision || paused && pausedOpen || Self.hasWords(since.fresh) }
    package func continueWork() throws {
        guard idle, !refusedCurrent, unsent.isEmpty else { return }
        owed = true
        let told = conversation?.outcomeInShort(open:true) ?? ""
        try message("The service connection was replaced while this request was in progress. The request is still open."
                    + (told.isEmpty ? "" : " " + told))
        try respond()
    }

    public func send(_ event: Object) throws {
        conversation?.sent(event)
        guard !closed else { throw CancellationError() }
        try transport.send(event)
        history.record(event)
        if let item = event["item"] as? Object, item["type"] as? String == "function_call_output",
           let id = item["call_id"] as? String { unanswered.remove(id) }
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
        withdrawCreate()
        activeTool?.cancel()
        transport.close()
    }

    // The CLI can explicitly sandbox clicks and keys to a trial. Without that
    // boundary there is no safe way to infer the effect of an arbitrary control.
    public var denyUnscopedActions = false

    private static func permittedWithoutScope(_ act: Act) -> Bool {
        guard act.review == nil, !act.declaresSubmission, !act.commands.isEmpty else { return false }
        return act.commands.allSatisfy { command in
            switch command {
            case .openApp, .scroll, .wait: return true
            case .type(let text):
                return text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
            case .click, .key, nil: return false
            }
        }
    }

    public func text(_ request: String) throws {
        try message(request)
        owed = true
        try respond()
    }

    // A text larger than one event goes out whole, in as many messages as it needs.
    private func message(_ text: String) throws {
        for part in Conversation.messages([text],more:Self.goesOn) {
            let item: Object = ["type": "message", "role": "user", "content": [["type": "input_text", "text": part.joined()]]]
            try send(["type": "response.item.create", "event_id": UUID().uuidString, "item": item])
        }
    }
    package static let goesOn = "The text before this goes on here:\n"

    // The largest screenshot leaves 16 KB in its event. When a note does not fit there, its long texts go ahead
    // whole, each once, in messages of their own.
    private func ahead(_ note: Object) throws -> Object {
        let keys = ["previous_request","current_request","typed_text","state"]
        guard keys.reduce(0,{ $0 + Conversation.size(note[$1] as? String ?? "") }) > 12_000 else { return note }
        var note = note, told = [(key: String, text: String)]()
        for key in keys {
            guard var text = note[key] as? String else { continue }
            for one in told { text = text.replacingOccurrences(of:one.text,with:"[\(one.key)]") }
            if Conversation.size(text) > 1_000 {
                try message("\(key):\n" + text)
                told.append((key,text))
                text = "A message before this has \(key), whole."
            }
            note[key] = text
        }
        return note
    }

    private func respond(replacing: Bool = false, continuing: Bool = false) throws {
        let held = withdrawCreate()
        let continuing = continuing && held?.continuing != false
        if unanswered.isEmpty { try send(["type": "response.create", "event_id": UUID().uuidString]) }
        silentRevision = nil
        if !hostTurn { since.ask() }
        requests.issue(replacing:replacing,continuing:continuing,at:clock.now,knew:since.known,check:hostTurn)
        if !unanswered.isEmpty { holdCreate() }
        if !continuing, speech?.winner == nil {
            speech?.request = creates
            speech?.waiting = false
            quietSpeech?.cancel()
            quietSpeech = nil
        }
        onResponseActivity?(true)
    }

    // The service refuses a response.create while a call it has begun lacks an output, and that
    // ends the session. A retired response keeps streaming, so its call can begin after the words
    // that replaced it. The create waits here for that output. The ledger already counts it.
    private var unanswered = Set<String>()
    private var streaming = Set<String>()    // Begun, with no finished item yet.
    private var streamedAt: ContinuousClock.Instant?
    private var heldCreate: Int?
    private var holding: Task<Void, Never>?
    // A call whose stream dies never finishes. Nothing can answer it, so the create goes out.
    package static let streamQuiet = Duration.seconds(10)

    private func followCall(_ type: String, _ event: Object) throws {
        guard type.hasPrefix("response.") else { return }
        streamedAt = clock.now
        if let call = Call(event) { conversation?.called(call) }
        let item = event["item"] as? Object
        if item?["type"] as? String == "function_call", let id = item?["call_id"] as? String, !seen.contains(id) {
            if type == "response.output_item.added" { unanswered.insert(id); streaming.insert(id) }
            else if type == "response.output_item.done", Call(event) != nil { streaming.remove(id) }
        }
        if Self.terminal.contains(type), !streaming.isEmpty {
            unanswered.subtract(streaming)
            streaming = []
            try releaseCreate()
        }
    }

    private func holdCreate() {
        let serial = creates, start = clock.now
        heldCreate = serial
        log.write("local",["type":"create_held","calls":unanswered.count])
        holding = Task { [weak self, clock] in
            var deadline = start + Self.streamQuiet
            while true {
                do { try await clock.sleep(until:deadline) } catch { return }
                guard let self, !Task.isCancelled, !self.closed, self.heldCreate == serial else { return }
                // A finished call always gets its output here. Only wait less for a silent stream.
                let next = max(start,self.streamedAt ?? start) + Self.streamQuiet
                if self.streaming.isEmpty || next > clock.now { deadline = max(next,clock.now + Self.streamQuiet); continue }
                self.unanswered.subtract(self.streaming)
                self.streaming = []
                do { try self.releaseCreate() } catch { self.close() }
                return
            }
        }
    }

    // Sends the held create once every call has its output, unless something newer replaced it.
    private func releaseCreate() throws {
        guard unanswered.isEmpty, let serial = heldCreate else { return }
        guard requests.awaits(serial) else { withdrawCreate(); return }
        heldCreate = nil
        holding?.cancel()
        try send(["type": "response.create", "event_id": UUID().uuidString])
    }

    @discardableResult private func withdrawCreate() -> ResponseLedger.Pending? {
        guard let serial = heldCreate else { return nil }
        heldCreate = nil
        holding?.cancel()
        let current = requests.awaits(serial)
        let entry = requests.withdraw(serial)
        return current ? entry : nil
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
        toldWords = ""
        handoffCreate = nil
        handedTo = nil
        wordsHeard = true
        guard let id = early else { return }
        early = nil
        wordsHeard = false
        wordless.remove(id)
        retired.remove(id)
        requests.restore(id)
        cancelRecovery("delegation")
        followUpDuringTool = working && responseID != id
        // What the older one still says is shown, also a check's news. Its later calls do not run.
        if let earlier = responseID, earlier != id { if hostTurn, toolOutstanding { retireResponse(earlier) } else { outrun.insert(earlier) } }
        selectResponse(id)
    }

    // Arm only after returning a tool result or a recheck. The previous response's
    // completion is bookkeeping. The next one's creation disarms it: a slow
    // response still needs the frame it was given.
    private func requestAfterResult(_ id: String, continuing: Bool = true) throws {
        try answerStops()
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
        + "The screenshot before this message is new."
    // The response that was dropped may be the only one that had the words, so they go along whole.
    static func mergedNote(_ words: String, past: String = "") -> String {
        if words.isEmpty { return mergedNote }
        if past.isEmpty { return mergedNote + " The user's newest request, repeated here in full and still open:\n" + words }
        return mergedNote + " The user's newest request, repeated here in full:\n" + words + "\n" + past
    }

    private func askAgain(after delay: Duration, _ row: Object, note: ((String,String) -> String)? = nil) {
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
                    if !self.hostTurn { self.markResent() }
                    try self.message(note(self.hostTurn ? "" : self.taskText,self.hostTurn ? "" : self.outcome()))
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

    private func picture(_ call: Call? = nil, result: BatchResult = BatchResult([]),
                         act: Act? = nil, approved: Bool = false, initial: Bool = false,
                         seen: ScreenChange? = nil, declined: Bool = false) async throws {
        let turn = epoch
        try checkTurn(turn)
        // A watch has just sampled the screen. Capture before anything else runs.
        // An act's result goes out also when the screen could not be watched. Then nothing is known of it.
        let stable: Bool?
        do {
            if initial { try await catchUp?() }     // The first picture of a connection is not settled.
            stable = if let seen { seen.settled }
                else if act != nil, !approved, !declined, let afterAction { try await afterAction() }
                else { initial ? false : try await settle() }
        } catch {
            guard act != nil, missingPicture?(error) != nil else { throw error }
            stable = nil
        }
        try checkTurn(turn)
        try Task.checkCancellation()
        // The response that made this call began before these words.
        if call != nil { since.carry(after:callHeard) }
        try sendPicture(call,result:result,act:act,approved:approved,stable:stable,
                        seen:seen,declined:declined)
        if overWork, !since.missing { clearHandoff() }
        if call != nil, !since.missing { claimCheck() }
    }

    // No suspension between the final turn check and the fresh screenshot.
    private func sendPicture(_ call: Call? = nil, result: BatchResult = BatchResult([]),
                             act: Act? = nil, approved: Bool = false, stable: Bool?,
                             seen: ScreenChange? = nil, watchEdit: Typed? = nil, declined: Bool = false) throws {
        let commands = act?.work
        var shot: Snapshot?, absent: String?
        do { shot = try capture() } catch {
            guard act != nil, let reason = missingPicture?(error) else { throw error }
            absent = "No picture came with this result: \(reason)."
        }
        var payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as! Object
        // A declined review ran nothing, so there is no result of Tandem's to check. What was
        // last seen of earlier work still stands. Behind open_app a part can have run before its card.
        if approved {
            payload["next_step"] = switch result.reach(posted:postingCounts().events > baseline.events) {
            case .ran: "The action on the card ran once. Its card is closed."
            case .part(let done): "The action on the card ran in part: \(done) of \(result.results.count) commands finished. Its card is closed."
            case .nothing: result.ranBefore > 0 ? "The press on the card did not run. Its card is closed."
                : "This attempt posted no input. Its card is closed."
            case .unknown: "The action on the card did not finish. What it did is unknown. Its card is closed."
            }
            if let press = act.flatMap(result.leftOut) {
                payload["next_step"] = "The \(press.ran) on the card ran. The \(press.left) behind it did not run. Its card is closed."
            }
        }
        if !declined || result.results.contains(.ok) {
            progress.observe(result, act: act, frame: shot?.frame.id ?? "", stable: stable == true,
                             approved: approved, recorded: approved, look: call?.name == "look")
        }
        payload["screen_changing"] = stable.map { !$0 }
        payload["picture_note"] = shot?.frame.note ?? absent
        // The capture excludes our own windows. Keep their content out of frames.
        if let cards = pinnedCards?() {
            payload["pinned_cards"] = cards
            payload["pinned_text_open"] = !cards.isEmpty
        }
        payload["change"] = seen?.outcome.rawValue
        // Without a picture the repeats and the screen cannot be compared.
        let unchanged = shot.map { repetitions.record(commands, screen: $0.fingerprint) } ?? false
        if shot != nil, let commands, !commands.isEmpty, repetitions.count > 1 {
            payload["consecutive_attempts"] = repetitions.count
            payload["screen_changed"] = repetitions.screenChanged
            if repetitions.count >= 3 {
                payload["repeated_action"] = true
                payload["reassess"] = unchanged
                    ? "The same action was proposed several times in a row. No screen change was detected."
                    : "The same action was proposed several times in a row. The screen changed in between."
            }
        }
        // A plain count for the model. Nothing else depends on it.
        if shot == nil || repetitions.screenChanged != false { inputsSinceChange = 0 }
        else if let act {
            inputsSinceChange += zip(act.commands,result.results).filter { command, status in
                switch command { case .wait, .scroll, nil: false; default: status == .ok }
            }.count
        }
        if act != nil, inputsSinceChange > 0 { payload["inputs_since_screen_changed"] = inputsSinceChange }
        payload["frame_id"] = shot?.frame.id
        payload["type"] = call == nil ? "frame" : "result"
        deferredInitialFrame = false
        latestFrame = shot?.frame.id
        if let id = latestFrame { pictures.append((id,creates)) }
        if pictures.count > 1024 { pictures.removeFirst() }   // As many as ToolBridge keeps.
        let waiting = since.waiting, first = !since.begun, request = spokenRequest
        if let words = since.next() {
            // The late words come with the request they belong to, from its first word.
            var start = first && request.words.hasSuffix(waiting) ? String(request.words.dropLast(waiting.count)) : "", note = ""
            if Self.hasWords(start) {
                note = "The user's whole request so far. You had its start before: “\(start.trimmingCharacters(in:.whitespacesAndNewlines))”. No earlier frame carried the rest."
            } else {
                start = ""
                note = "What the user said since this call's response began, newest last. No earlier frame carried it."
            }
            if since.missing { note = (start.isEmpty ? "" : note + " ") + "The user kept talking. The rest follows in the next frame." }
            if first, let fact = earlierRequest(request) { note += " " + fact }
            payload["heard_since_timer"] = log.safe(start + words)
            payload["heard_note"] = log.safe(note)
        }
        settledFrame = stable == true ? shot?.frame.id : nil
        changedSinceShot = false
        if epoch > 0 {
            if call == nil, speech?.settled == false {
                if let pausedTask { speech?.goal = pausedTask }
                takeover = speech.map(speechNote)
                since.tell(written:true)
                pausedTask = nil
            } else if let pausedTask, call == nil {
                let current = log.safe(taskText)
                var state = "The user used the Mac and Tandem paused. Input is quiet now."
                takeover = ["previous_request":pausedTask]
                if steered {
                    steered = false
                    state = "The user typed a new instruction, current_request, while previous_request was running. " + (cutAction ? "That work was interrupted." : "No action was running.")
                    takeover?["current_request"] = current
                } else if current != pausedTask {
                    takeover?["current_request"] = current
                    state += " The user has since made a new request, current_request."
                }
                if unsent.count > 1 {
                    state += " The user typed several requests in a row. Each is its own message, in order. None has been started."
                }
                takeover?["state"] = state
                self.pausedTask = nil
            }
            if call == nil, var note = takeover {
                let past = hostTurn ? "" : try outcome(limit:8_000)
                if let state = note["state"] as? String {
                    var earlier = ""
                    let previous = note["previous_request"] as? String ?? ""
                    if let current = note["current_request"] as? String, Self.hasWords(previous), previous != current,
                       let told = conversation?.outcomeInShort(of:previous,open:pausedOpen), !told.isEmpty { earlier = "About previous_request: " + told }
                    note["state"] = [state.trimmingCharacters(in:.whitespaces),earlier,earlierRequest(request) ?? "",past].filter { !$0.isEmpty }.joined(separator:" ")
                }
                payload["takeover"] = note
            }
        }
        if let call { payload["call_id"] = call.id }
        if call != nil, checkpointDue {
            checkpointDue = false
            payload["checkpoint"] = Self.checkpointNote
        }
        if watchEdit != nil { payload["takeover"] = ["state":"The user interrupted this watch check."] }
        if call == nil, let typed = watchEdit ?? typed, var note = payload["takeover"] as? Object {
            note["typed_count"] = typed.count
            note["state"] = "\(note["state"] ?? "") typed_count is how many characters Tandem had sent when it was interrupted, and typed_text is that text. The user's own edits may be next to it."
            payload["takeover"] = note
            log.write("local", payload)
            note["typed_text"] = typed.text
            payload["takeover"] = note
        } else { log.write("local", payload) }
        if call == nil, let note = payload["takeover"] as? Object { payload["takeover"] = try ahead(note) }
        if let shot {
            for event in try Model.live.picture(shot.frame, jpeg: shot.jpeg, result: payload, callID: call?.id) { try send(event) }
        } else if let call { try toolOutput(call.id,payload) }
        if call != nil { pendingCall = nil }
    }

    private func handle(_ call: Call, horizon: Int, heard: Int, check: Bool) async throws -> String? {
        callOfCheck = check
        seen.insert(call.id)
        if paused || awaitingTurn {
            try interrupt(call.id,reason:pauseReason)
            return nil
        }
        try chargeCall()
        // Any picture since the last takeover, stop or typed request is good. Newer pictures do not
        // matter. Without one the commands come back unrun, with a current picture.
        let cited = pictures.last { $0.id == call.action?.frame_id }
        if call.name == "act", cited == nil || call.id == secondAnswer,
           let act = try? JSONDecoder().decode(Act.self,from:Data(call.arguments.utf8)) {
            let turn = epoch
            baseline = postingCounts()
            pendingCall = call.id
            defer { if pendingCall == call.id { pendingCall = nil } }
            log.write("local",["type":"stale_frame","call_id":call.id])
            let held = BatchResult(Array(repeating:.stale,count:max(1,act.commands.count)))
            do {
                try await picture(call,result:held,act:act,declined:true)
                try requestAfterResult(call.id)
            } catch where epoch != turn && !closed {}   // pause() already answered this call.
            return nil
        }
        // Only that message carried this frame's name, and it cannot be guessed (FrameRecord.name),
        // so everything sent up to it has arrived.
        if let cited { onDelivered?(cited.creates + 1) }
        callHeard = heard
        since.serve(heard)
        batch = nil
        takeover = nil
        typed = nil
        speech?.settled = true
        requests.collapse(through:horizon)
        delegated = true
        let turn = epoch, request = requestRevision
        baseline = postingCounts()
        pendingCall = call.id
        commandsAtStart = completedCommands
        appReceipt = false
        defer {
            pendingCall = nil
            if queuedTools.isEmpty { followUpDuringTool = false }
        }
        log.write("receive", ["type": "response.output_item.done", "item": [
            "type": "function_call", "call_id": call.id, "name": call.name, "arguments": Conversation.logged(call.name,call.arguments)]])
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
            defer {
                activeTool = nil
                try? answerStops()
                if call.name == "act" || call.name == "look" { onActEnd?() }
            }
            return try await work.value
        } catch where terminalFailure != nil {
            throw terminalFailure ?? error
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

    private func countedExecution(_ act: Act, approved: Bool) async throws -> BatchResult {
        let request = requestRevision
        var result: BatchResult?
        // Before anything else can fail. A takeover or a lost connection can end this call.
        defer { if approved { progress.reviewed.record(result?.reach(posted:postingCounts().events > baseline.events) ?? .unknown,request:request) } }
        executingCall = pendingCall
        defer { executingCall = nil }
        let outcome = try await execute(act,approved)
        result = outcome
        return outcome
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
                guard let seen = try await watch(call,min(window,5000),observe) else { return nil }
                try await picture(call,result:BatchResult([],note:seen.outcome == .changed ? nil
                    : "No settled change was seen."),seen:seen)
            } else { try await picture(call) }
        } else if call.name == "act", let act = try? JSONDecoder().decode(Act.self, from: Data(call.arguments.utf8)) {
            if (!transport.legacyActions && act.effect == nil) || (act.effect != nil && act.review == .invalid) {
                let reason = act.effect == .security
                    ? "No input ran. Security approval belongs to the user."
                    : "No input ran. The call is malformed: effect is not one of the listed values, or send does not match its schema."
                let held = BatchResult(Array(repeating:.invalid,count:max(1,act.commands.count)),note:reason)
                conversation?.didNothing(call.id)
                try await picture(call,result:held,act:act)
                try requestAfterResult(call.id)
                return nil
            }
            if denyUnscopedActions && !Self.permittedWithoutScope(act) {
                log.write("local", ["type":"decision","call_id":call.id,"allowed":false,"reason":"deny_risky"])
                close()
                return "REFUSED"
            }
            batch = (call.id,act.commands.count,nil)
            guard stops.isEmpty else { return try await stopped(call,act) }
            var approved = false
            let risky = act.review != nil || act.declaresSubmission
            var result = risky ? BatchResult([.confirm]) : try await countedExecution(act,approved:false)
            try checkTurn(turn)
            if result.results.contains(.confirm) {
                invalidReview = nil
                withheldRevision = nil   // The action reached the user. Their answer is what counts now.
                log.write("local", ["type": "needs_confirmation", "call_id": call.id])
                confirming = true
                defer { confirming = false }
                defer { onApprovedBatchEnd?() }
                cardExpired = false
                onCard?(call.id)
                let decision = await review(call.arguments)
                try checkTurn(turn)
                log.write("local", ["type": "decision", "allowed": decision == .approved, "call_id": call.id])
                let shown = reviewFact
                let first = result
                guard stops.isEmpty || closed else { return try await stopped(call,act,shown,after:first) }
                if case .invalidated(let change) = decision, !closed {
                    withheldRevision = requestRevision
                    invalidReview = change
                    onInvalidatedReview?()
                    var held = BatchResult(Array(repeating:.stale,count:act.commands.count),note:change.message)
                    held.card_showed = shown
                    held.putBehind(first)
                    try await picture(call, result: held, act: act, declined: true)
                    if first.results.first == .ok { onResultSent?(creates) }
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
                    try await picture(call, result: Self.denied(act,shown,expired:cardExpired,after:first), act: act, declined: true)
                    if first.results.first == .ok { onResultSent?(creates) }
                    try requestAfterResult(call.id)
                    return nil
                }
                approved = true
                refusedRevision = nil   // A later attempt went ahead.
                onApprovedReview?()
                result = try await countedExecution(act,approved:true)
                result.card_showed = shown
                if result.pressRan { onApprovedEffect?() }
                try checkTurn(turn)
            }
            if !stops.isEmpty { result = Self.cut(result) }
            batch?.results = result.results
            completedCommands += result.results.filter { $0 == .ok }.count
            try await picture(call, result: result, act: act, approved: approved)
            onResultSent?(creates)
            if result.results.contains(.interrupted) { return "INTERRUPTED" }
        } else if let appTool, appTools.contains(call.name) {
            // The task list is the app's own record. It touches nothing on the Mac.
            // A reply of the check's that has not been given the user's words is still the check's.
            let host = hostTurn || callHeard < userFrom || callOfCheck
            let result = appTool(call.name, call.arguments, !host)
            try checkTurn(turn)
            log.write("local", ["type": "app_tool", "tool": call.name, "call_id": call.id,
                                "status": result["status"] as? String ?? "", "host_turn": host])
            try toolOutput(call.id, result)
            // A list or progress update can be part of ongoing work.
            // Only a card receipt or a closed task establishes a boundary.
            let state = (result["task"] as? Object)?["state"] as? String
            appReceipt = !host && result["status"] as? String == "ok" &&
                (result["cards"] is [Object] || state == "done" || state == "cancelled")
        } else if let memory, Self.memoryTools.contains(call.name) {
            // Notes are data. The result never includes a screenshot or an approval.
            // A scheduled check can save a useful note, but the user did not ask
            // for it during this turn. Keep automatic notes attributed to Tandem.
            var arguments = call.arguments
            if hostTurn || callHeard < userFrom || callOfCheck, call.name == "remember",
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
            conversation?.didNothing(call.id)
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
        let handoffRevision: Int
        let horizon: Int
        let heard: Int          // Words since the last review when this response began.
        let unbacked: Bool      // Voice output that arrived with no finished work behind it.
        let spoken: Bool        // A delegation that no request from this Mac asked for.
        let receiptTurn: Bool   // A new spoken instruction crossing the prior app answer.
        let over: Bool          // Words said over running work.
        let older: Bool         // From a response that Live has since replaced with one for newer words.
        let served: Bool        // The first words of a delegation that came before them.
        let count: Int          // Words heard so far, these included.
        let total: Int          // Pieces of transcript so far.
        let check: Bool         // From a response that may be a check's late reply.
        let trailed: Int        // The same, when the response that ends here had first said anything.
        init(_ outer: Object, epoch: Int, startsSpeech: Bool = false, horizon: Int = 0, heard: Int = 0,
             handoffRevision: Int = 0, unbacked: Bool = false, spoken: Bool = false, receiptTurn: Bool = false, over: Bool = false, older: Bool = false,
             served: Bool = false, count: Int = 0, total: Int = 0, trailed: Int = 0, check: Bool = false) {
            self.check = check
            self.total = total
            self.over = over
            self.older = older
            self.served = served
            self.count = count
            self.trailed = trailed
            self.receiptTurn = receiptTurn
            self.handoffRevision = handoffRevision
            self.unbacked = unbacked
            self.spoken = spoken
            self.outer = outer
            self.horizon = horizon
            self.heard = heard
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
    package var onCard: ((String) -> Void)?       // An act was accepted and goes to its card.
    private var invalidReview: ToolBridge.Review.Change?
    package var invalidReviewMessage: String? {
        invalidReview?.message
    }
    // What the card showed, and whether a message like it was already posted.
    package var reviewFact: String?
    public var onRefused: (() -> Void)?
    // An action of this request was held back before review and has not been reviewed since.
    private var withheldRevision: Int?
    public var withheldCurrent: Bool { withheldRevision == requestRevision }
    public private(set) var answeredWithheld = false
    public static let withheldAnswer = "Tandem's record: the action did not run. 0 inputs were posted."
    // The review cleared one specific action, before anything runs. Then: every
    // command of that approved action ran. A partial or interrupted batch does not report.
    public var onApprovedReview: (() -> Void)?
    public var onApprovedEffect: (() -> Void)?
    // True while onAnswer runs for a request in which the user declined an action. The No holds
    // for the whole request, through any other work, so the app reports that one outcome in its
    // own words: the model's sentence cannot turn a declined action into a finished one. The
    // words name the declined action and any earlier reviewed action that did run.
    public private(set) var answeredDeclined = false
    public private(set) var answeredEarlier: String?
    public static let declinedAnswer = "Tandem's record: the card was stopped. The action did not run. 0 inputs were posted."
    // Live delegated new words of the user's as a request of their own while earlier work was
    // open. The app drops a standing No with it. Nothing else lifts one: not words that stay in
    // the running request, a repeated delegation, a revised task, a retry or a new connection.
    public var onNewRequest: (() -> Void)?
    // A new connection inherits a No given on the old one. It holds until the user
    // types or speaks a new request, exactly as on the connection where it was given.
    package func endRefusal() { refusedRevision = nil }
    public func carryRefusal() { refusedRevision = requestRevision }
    // A new connection made while the user's hands are on the Mac starts paused.
    // Nothing is sent or run until the app resumes it and takes a fresh screenshot.
    public func startPaused(_ task: String, open: Bool = true) {
        guard !closed, !paused else { return }
        // Counted as a takeover, so the first screenshot carries the earlier request
        // and only frames taken after the resume can be acted on.
        requests.interrupt()
        pausedDelegation = nil
        paused = true
        pauseReason = "user_input"
        awaitingTurn = true
        latestFrame = nil
        pictures = []
        taskText = task
        pausedTask = task.isEmpty ? nil : log.safe(task)
        pausedOpen = open
        deferredInitialFrame = task.isEmpty
        log.write("local", ["type": "start_paused"])
    }
    package var cardExpired = false
    private static func denied(_ act: Act, _ shown: String?, expired: Bool, after first: BatchResult) -> BatchResult {
        var result = BatchResult(Array(repeating: .skipped, count: max(1, act.commands.count)),
                    note: (expired ? "The card expired without an answer. It did not run." : "The user stopped this attempt. It did not run."))
        result.card_showed = shown
        result.putBehind(first)
        return result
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
    private var cutAction = false      // An action was running when the newest pause began.

    // Long-term memory, when the user has turned it on. Takes the tool name and
    // its arguments and returns the tool result.
    public var memory: ((String, String) -> Object)?
    private static let memoryTools: Set<String> = ["remember", "recall", "forget", "revise"]

    // Tools answered by the app without touching the Mac: (name, JSON arguments, turn started by the user).
    public var pinnedCards: (() -> [Object]?)?
    public var pinnedTextOpen: (() -> Bool?)?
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
    // The newest response to this request finished and said nothing. A touch is still followed by a recheck.
    // A lost connection asks nothing.
    private var silentRevision: Int?
    // A request that was sent again, because its response was not used or its connection ended before the answer.
    // If the next reply is text only and no action has run since, one reminder follows. `sent`: it went out.
    // `done`: the work recorded when that happened.
    private var resent: (request: Int, done: Int, sent: Bool)?
    private func markResent(from old: LiveBrain? = nil) {
        let last = old ?? self, sent = last.resent.map { $0.request == last.requestRevision && $0.sent } ?? false
        resent = (requestRevision,conversation?.workDone ?? 0,sent)
    }
    // The open request goes on here. A reminder it already had is not repeated.
    package func inheritResent(from old: LiveBrain) { markResent(from:old) }
    static let reminderNote = "This request was interrupted and sent again, the last reply was text only, and no action has run since. "
        + "The screenshot before this message is new. The user's request, repeated here in full:\n"
    private var reminderDue: Bool {
        guard let resent, resent.request == requestRevision, !resent.sent, !hostTurn, !refusedCurrent, !withheldCurrent,
              let conversation, conversation.newestRequest != nil else { return false }
        return conversation.workDone == resent.done
    }
    package private(set) var reminding = false      // The answer being reported is followed by the reminder.
    private func remind() async throws {
        let turn = epoch, request = requestRevision
        resent?.sent = true
        owed = true
        do {
            try await picture()
            try checkTurn(turn)
        } catch where epoch != turn && !closed { return }
        // Newer words take its place.
        guard request == requestRevision, !requests.hasCurrent, !hearing, !handoffPending, !Self.hasWords(since.fresh),
              requests.announced.isSubset(of:cancelledResponses), let words = conversation?.newestRequest else { return }
        let parts = [earlierRequest(heard) ?? "",Self.reminderNote + words,try outcome()].filter { !$0.isEmpty }
        nextTurn = false
        try message(parts.joined(separator:"\n"))
        try respond()
    }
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
        defer { handUnserved() }     // Said while the user had the Mac.
        awaitingTurn = false
        pausedTask = nil
        if hostTurn, let typed, !watchKeys.isEmpty { interruptedWatch = (watchKeys,typed) }
        typed = nil
        deferredInitialFrame = false
    }
    // A typed request owns its turn while submit awaits the screen, before any
    // response exists. Check this before consuming a pending watch as well.
    private var preparingWake = false
    package var canWake: Bool { idle && unsent.isEmpty && !preparingWake }

    // The app saw the screen change, or a timed check came due. Send a fresh screenshot
    // with the open watches and let the model decide. False if anything else is going on.
    public func wake(_ note: String, revisions: [String:Int] = [:]) async throws -> Bool {
        guard canWake else { return false }
        // The user may submit while this check settles. Commit the wake note,
        // picture and response request together only if the turn is still free.
        let turn = epoch, revision = requestRevision
        preparingWake = true
        defer { preparingWake = false }
        let stable = try await settle()
        try checkTurn(turn)
        try Task.checkCancellation()
        guard revision == requestRevision, idle, unsent.isEmpty else { return false }
        hostTurn = true
        userFrom = 0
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
        try sendPicture(stable:stable,watchEdit:edit)
        if overWork, !since.missing { clearHandoff() }
        if edit != nil { interruptedWatch = nil }
        try respond()
        return true
    }
    // Text for a rebuilt conversation after the connection was renewed. Sent before the first screenshot.
    public var seed = [String]()
    package var conversation: Conversation?    // Everything so far in this session. The app keeps it.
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
            // Ordered parts in as few messages as fit, so the past spends few history items.
            let messages = Conversation.messages(seed)
            for message in messages {
                try send(["type":"response.item.create","event_id":UUID().uuidString,
                          "item":["type":"message","role":"user",
                                  "content":message.map { ["type":"input_text","text":$0] }] as Object])
            }
            log.write("local",["type":"seeded","messages":messages.count,"parts":seed.count,"bytes":history.bytes])
        }
    }

    // The user's Stop control. It ends the current task the way the model's
    // stop tool does and keeps the conversation for the next request.
    public func stopTask() throws {
        guard !closed else { return }
        log.write("local", ["type": "task_stop", "paused": paused, "call": pendingCall != nil])
        conversation?.stop()
        // Revoke the ticket and release held input before any transport write.
        onRequestStop?()
        try pause(reason: "stop")
        pausedTask = nil
        since.close()
        if !heard.ended { heard.ended = true; heard.end = Heard.stopped }
        speech = nil
        resent = nil
        cutResponse = false
        taskText = ""
        completedCommands = 0
        resume()
        let note = "The user pressed Stop. That request ended."
        try send(["type": "response.item.create", "event_id": UUID().uuidString,
                  "item": ["type": "message", "role": "user",
                           "content": [["type": "input_text", "text": note]]] as Object])
        owed = false
        onAnswer?("Stopped")
    }

    // The model's stop ends input that has not run. The response that called it and the request go on,
    // so a corrected action can follow in the same turn.
    public var onModelStop: (() -> Void)?
    private var stops = [(id: String, cancelled: [Object])]()          // Answered after the call they ended.
    private var batch: (id: String, commands: Int, results: [CommandResult]?)?
    private func stopRequest(_ call: Call) throws {
        guard seen.insert(call.id).inserted else { return }
        log.write("receive", ["type":"stop_request", "call_id":call.id])
        // Revoke the ticket and release held input before any transport write.
        onModelStop?()
        var cancelled = [Object]()
        let queued = queuedTools
        queuedTools = []
        for (id,commands) in queued where seen.insert(id).inserted {
            try interrupt(id,reason:"stop",releasing:false)
            cancelled.append(["call_id":id,"ran":0,"not_run":commands])
        }
        stops.append((call.id,cancelled))
        if let id = watching?.call {
            endWatch("stop")
            activeTool?.cancel()
            try interrupt(id,reason:"stop",releasing:false)
        } else if activeTool != nil {
            unanswered.insert(call.id)   // The next create waits for this output too.
            return
        }
        // Nothing was running. While the user has control, the turn after it asks.
        if paused || awaitingTurn { try answerStops() } else { try requestAfterResult(call.id) }
    }
    private func answerStops() throws {
        guard !stops.isEmpty else { return }
        var open = [Object](), completed = [Object]()
        if activeTool != nil, let batch {
            var row: Object = ["call_id":batch.id], ran = 0
            if let results = batch.results ?? (confirming ? [] : nil) {
                ran = results.filter { $0 == .ok }.count
                let cut = results.filter { $0 == .stopped }.count
                row["ran"] = ran
                row["not_run"] = batch.commands - ran - cut
                if cut > 0 { row["interrupted"] = cut }
            } else { row["interrupted"] = batch.commands }   // Still unwinding. Its own result has the input count.
            if ran == batch.commands { completed.append(row) } else { open.append(row) }
        }
        let answered = stops
        stops = []
        for stop in answered {
            try toolOutput(stop.id,["status":"stopped","cancelled":open + stop.cancelled,"completed":completed])
        }
        try releaseCreate()
    }
    // The executor reports every cut as the user's input. Here the assistant's stop made it.
    private static func cut(_ result: BatchResult) -> BatchResult {
        guard let first = result.results.firstIndex(of:.interrupted) else { return result }
        var result = result
        for i in result.results.indices.dropFirst(first) { result.results[i] = i == first ? .stopped : .skipped }
        result.note = "The assistant called stop while this batch ran."
        return result
    }
    private func stopped(_ call: Call, _ act: Act, _ shown: String? = nil, after first: BatchResult = BatchResult([])) async throws -> String? {
        var result = BatchResult(Array(repeating:.skipped,count:max(1,act.commands.count)),
                                 note:"The assistant called stop before this ran. It did not run.")
        result.card_showed = shown
        result.putBehind(first)
        batch?.results = result.results
        try await picture(call,result:result,act:act,declined:true)
        if first.results.first == .ok { onResultSent?(creates) }
        try requestAfterResult(call.id)
        return nil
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

    // What the user said, until a response has answered it. A response cannot know words said after it
    // began, so the result of its call takes them along, whole, in as many frames as it needs.
    package struct Since {
        private struct Piece { let text: String, words: Bool, number: Int, place: Int }
        private var pieces = [Piece](), sent = 0
        package private(set) var count = 0       // Every delta with words, for the whole session.
        package private(set) var total = 0       // Every delta.
        package private(set) var carried = false
        package private(set) var begun = false   // Some of the words on their way have gone out.
        package private(set) var known = 0       // The model has been given this many.
        private var written = 0                  // Of those, the ones a message of Tandem's own carried.
        package private(set) var served = 0      // Carried by the request of a response that acted, answered or ended in silence.
        private var covered = 0                  // Said before such a response began, so the service had them.
        static let frameLimit = 12_000, pieceLimit = 2_000

        package mutating func hear(_ delta: String, words: Bool) {
            if words { count += 1 }
            total += 1
            // No request is this long. The conversation's own copy is shortened as well.
            if !carried, pieces.count > 5_000 { pieces.removeFirst(1_000); sent = max(0,sent - 1_000) }
            // A piece counts only with its last part, so half a delta is never enough.
            var rest = Substring(delta)
            while !rest.isEmpty {
                let part = rest.prefix(Self.pieceLimit)
                rest = rest.dropFirst(part.count)
                pieces.append(Piece(text:String(part),words:words && rest.isEmpty,number:count,place:total))
            }
        }
        private var asked = 0                    // Of those, the ones a response was asked for with.
        // A response is made with what the model has been given. The result of a call gives words and asks for nothing.
        package mutating func ask() { asked = known }
        // The model has everything said so far: Live made a response from it, or a message carries it.
        package mutating func tell(through: Int? = nil, written: Bool = false) { known = max(known,through ?? count); if written { self.written = known } }
        // A response that knew this much acted, answered or ended in silence.
        package mutating func serve(_ heard: Int) {
            served = max(served,heard)
            let done = pieces.prefix { $0.number <= served }.count
            guard !carried else { return }       // Still on their way to the model.
            pieces.removeFirst(done)
            sent = max(0,sent - done)
        }
        // The user stopped or typed something else.
        package mutating func close() { known = count; serve(count) }
        package mutating func cover(_ heard: Int) { covered = max(covered,heard) }
        package var unserved: String { pieces.filter { $0.number > served }.map(\.text).joined() }
        package func more(than heard: Int) -> Bool { pieces.contains { $0.words && $0.number > heard } }
        // A response was asked for with some of the waiting words, and it was not used or its connection ended.
        package var discarded: Bool { pieces.contains { $0.words && $0.number > max(served,covered) && $0.number <= asked } }
        // Words no response has had. Only they make a handover.
        package var fresh: String { pieces.filter { $0.number > max(served,covered) }.map(\.text).joined() }
        // What came after this many deltas.
        package func after(_ place: Int) -> String { pieces.filter { $0.place > place }.map(\.text).joined() }
        package var waiting: String { carried ? pieces[sent...].map(\.text).joined() : "" }
        package mutating func carry(after heard: Int) {
            if !carried { while sent < pieces.count, pieces[sent].number <= max(heard,written) { sent += 1 } }
            carried = true
        }
        package var missing: Bool { carried && pieces[sent...].contains { $0.words } }
        package mutating func next() -> String? {
            guard carried else { return nil }
            guard missing else { settle(); return nil }
            var text = "", size = 0
            begun = true
            while sent < pieces.count {
                let more = pieces[sent].text.utf8.count
                if size > 0, size + more > Self.frameLimit { break }
                text += pieces[sent].text
                size += more
                sent += 1
            }
            if !missing { settle() }
            return text
        }
        private mutating func settle() { sent = pieces.count; carried = false; begun = false; known = count; serve(served) }
    }
    package private(set) var since = Since()
    private var callHeard = 0     // Heard when the response of the running call began.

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
            // An open request takes its marks. Without one they wait for words.
            guard hostTurn || heard.ended || !Self.hasWords(heard.words + heard.tail), !recent(wordsAt) else { return delta }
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
        if !marker, let delta = event["delta"] as? String {
            if Self.hasWords(delta) { conversation?.saying(after:log.safe(spokenRequest.words.trimmingCharacters(in:.whitespacesAndNewlines))) }
            since.hear(delta,words:Self.hasWords(delta))
        }
        // Speech ends nothing. Work goes on until the model stops it or the user takes over.
        let checking = hostTurn && !marker && (responseID != nil || !requests.isEmpty)
        let betweenActions = progress.acted && completedCommands > 0 && owed && (!hearing || delegated)
            && (responseID != nil || !requests.isEmpty)
        let working = !paused && (toolOutstanding || checking || betweenActions)
        let delta = marker ? "" : event["delta"] as? String ?? ""
        defer { if !marker { hear(delta) } }
        if marker {
            trailing = false
            if let id = event["event_id"] as? String, !seenMarkers.insert(id).inserted { return false }
            return !working
        } else {
            // A queued or running tool already establishes the handoff,
            // including typed requests and automatic rechecks.
            guard Self.hasWords(delta) else {
                if handoffPending { unhanded = keep(unhanded + delta) }
                return false
            }
            let restored = early != nil
            servedNow = restored
            if trailing { trailed = since.count }
            hearWords(working:working)
            // A cancelled reply keeps its ID until it ends, but cannot serve
            // any part of the new utterance, including its first words.
            let finishing = responseID.map(cancelledResponses.contains) == true
            // The reader owns the fallback transcript. Speech can start
            // between a card result and response.created for its old answer.
            // Protect the first delta before that answer can clear it.
            let overlap = afterReceipt || (appReceipt && !refusedCurrent && !withheldCurrent)
            // After a takeover its own recheck takes the words, until that has gone out.
            if !restored, !paused, speech?.settled != false || speech?.waiting == false,
               working || overlap || responseID == nil || finishing, requests.announced.isEmpty {
                if !handoffPending { withheldLogged = false }
                afterReceipt = overlap
                overWork = overWork || working
                voiceUnbacked = true
                unhanded = keep(unhanded + delta)
                armHandoff()
            }
            requests.heardWords()
            overWorkNow = working
            return false
        }
    }

    private func readEvents(_ queue: AsyncThrowingStream<Received, Error>.Continuation) async {
        defer {
            ended = true
            if confirming || transport.link == .down { revokeTransport(Failure(Self.closedMessage)) }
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
                try followCall(type,event)
                let response = event["response"] as? Object
                let id = response?["id"] as? String ?? event["response_id"] as? String
                    ?? outer["response_id"] as? String
                var spokenDelegation = false
                let claimingReceipt = type == "session.delegation.created" && afterReceipt && !restoring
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
                    let matched = requests.pairDelegation(delegated,words:wordsHeard)
                    if let delegated, matched, !known, handoffCreate != nil,
                       requests.claimedCreate(delegated) == handoffCreate { handedTo = delegated }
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
                        let earlier = responseID
                        selectResponse(delegated)
                        // Its accepted calls still run in order. What it has not sent yet belongs to the new one.
                        if !matched, let earlier, earlier != delegated {
                            if toolOutstanding { retireResponse(earlier) } else { outrun.insert(earlier) }
                        }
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
                    // Nobody asked for this one, and Live delegated the handed-over words to another:
                    // that delegation was Live's own. Whichever began first serves them.
                    let second = requests.matched(id) == nil && requests.onlyContinuations ? handedTo.flatMap { $0 == id ? nil : $0 } : nil
                    let swapped = second.map { requests.claimed($0) } == true
                    if let second, swapped { requests.passClaim(from:second,to:id); retireWordless(second); handedTo = nil }
                    let claimed = requests.claimed(id)
                    let issued = requests.pairResponse(id)
                    // The service is answering a request that followed a tool result. The channel is
                    // ordered, so it has every earlier message. A delegation's claim, or a create
                    // that was collapsed, leaves open which request this answers.
                    if let issued, issued.continuing, !claimed, !requests.ambiguous { reply = (id,issued.serial) }
                    horizon = creates
                    // Tandem's own create knows the words given before it went out, Live's all of them.
                    if issued == nil { since.tell(); since.ask() }
                    replyKnew = issued?.knew ?? since.known
                    trailing = issued == nil
                    // The service has every word said before a response begins, so its answer covers them.
                    // They stay part of an open request. A result repeats the ones Tandem never wrote.
                    replyOwn = issued != nil
                    if let issued, !issued.check, requests.checkDischarged { checkReply = id; requests.checkReplied() }
                    // A check's reply was asked about the watch, so words nobody gave it are still owed.
                    trailed = hostTurn && issued != nil ? replyKnew : since.count
                    // Asked for before the newest words. They go with its result, or after its answer.
                    if let issued, issued.heard, handoffPending, !afterReceipt, !paused, requests.isCurrent(issued) { overWork = true }
                    logPair(type,id,requests.matched(id) == true)
                    let running = responseID
                    // Do not retire a spoken delegation that is still waiting its turn.
                    if let next = responseID, requests.announced.contains(next) { responseID = id } else { selectResponse(id) }
                    if let issued {
                        if !claimed, !paused, !retired.contains(id), !requests.isCurrent(issued) { mispaired = id }
                        if issued.request != requestRevision { retired.insert(id) }
                        if !requests.isCurrent(issued) { overtaken.insert(id) }
                        if paused || issued.epoch != epoch || retired.contains(id) { retireResponse() }
                    } else if paused {
                        // A spoken reply can start during takeover and occupy the
                        // service through the recheck. None of its actions ran.
                        // Use the same bounded recovery as other displaced replies.
                        if new { pausedDelegation = (id,nil) }
                        retireResponse()
                    }
                    if !paused, !retired.contains(id), losesTurn(id,issued) || second != nil && !swapped && issued == nil {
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
                overWorkNow = false
                servedNow = false
                let startsSpeech = try observeSpeech(type,event:event)
                if Self.speechMarkers.contains(type) {
                    if startsSpeech { queue.yield(Received(outer,epoch:epoch,startsSpeech:true)) }
                    continue
                }
                // A delegated response has been announced and has not begun. Unnamed output until then
                // belongs to the response it displaced, so it cannot act, answer or end in its place.
                var origin = id, older = false
                if let old = lingering, type.hasPrefix("response.") {
                    if id == nil, responseID.map(requests.announced.contains) == true,
                       Call(outer) == nil, outrun.contains(old), !cancelledResponses.contains(old) {
                        origin = old
                    } else if id == nil, responseID.map(requests.announced.contains) == true {
                        if outrun.contains(old) { retireResponse(old) }
                        if let call = Call(outer), seen.insert(call.id).inserted { try interrupt(call.id,reason:"stale_response") }
                        if Self.terminal.contains(type) { lingering = nil }
                        continue
                    }
                    if origin == old && Self.terminal.contains(type) || responseID.map(requests.announced.contains) != true { lingering = nil }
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
                    // The words can still be on their way when the response they caused calls stop.
                    let ahead = (id ?? responseID).map(unasked.contains) == true && activeTool != nil
                    if !ahead, let origin = id ?? responseID, retired.contains(origin) || origin != responseID
                        || hostTurn && !speechPending && cancelledResponses.contains(origin) {
                        if seen.insert(call.id).inserted { try interrupt(call.id,reason:"stale_response") }
                    } else { try stopRequest(call) }
                    continue
                }
                if type.hasPrefix("response.") {
                    let current = origin ?? responseID
                    older = current.map(outrun.contains) == true
                    if older, Call(outer) != nil { retireResponse(current) }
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
                        var expedite = false
                        if let pending = pausedDelegation, pending.id == current {
                            pausedDelegation = nil
                            expedite = requests.canExpediteRecheck(pending.recheck,
                                after:clock.now + Self.mergedQuiet, timeout:silenceDelay)
                        }
                        if overtaken.remove(current) != nil || expedite, responseID == nil, stillUnanswered(requestRevision) {
                            askAgain(after:Self.mergedQuiet,["type":"merged_retry"],note:{ Self.mergedNote($0,past:$1) })
                        }
                    }
                    // A request that never got a response leaves its place in line to the next one, the
                    // reply to this request's tool result. Nobody can guess a frame's name. An act
                    // that cites the one sent with that result comes from a model that has read both
                    // the newest words and the result, so it is this request's own reply.
                    if let current, current == mispaired, current == responseID, !paused, !awaitingTurn,
                       requests.awaitsResultReply, let frame = Call(outer)?.action?.frame_id, frame == latestFrame {
                        mispaired = nil
                        cancelledResponses.remove(current)
                        retired.remove(current)
                        overtaken.remove(current)
                        silence?.cancel()
                        restored = (current,frame)
                        log.write("local",["type":"response_restored","response_tag":Self.tag(current)])
                    } else if let first = restored, let current, current != first.response, let call = Call(outer) {
                        if call.action?.frame_id == first.frame { secondAnswer = call.id }
                        restored = nil
                    }
                    if let current, cancelledResponses.contains(current) {
                        if Self.terminal.contains(type), let usage = response?["usage"] { log.write("receive",["type":type,"usage":usage]) }
                        if let call = Call(outer), seen.insert(call.id).inserted { try interrupt(call.id,reason:cutOff[current] ?? "stale_response") }
                        continue
                    }
                }
                if !paused, ["session.delegation.created","response.created","response.in_progress"].contains(type) {
                    onResponseActivity?(true)
                }
                if type == "session.input_transcript.delta",
                   !(event["delta"] as? String ?? "").trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { turnRead = true }
                // A response is serving the words after all.
                if handoffPending, !afterReceipt, !overWork, type == "response.created" || type.hasPrefix("response.output_text") || Call(outer) != nil {
                    clearHandoff()
                }
                // Only new user speech extends the quiet period. An ongoing
                // acknowledgement must not postpone the desktop handoff.
                let voice = type == "session.output_transcript.delta"
                if voice || type.hasPrefix("response.output") || Call(outer) != nil || Self.terminal.contains(type) { trailing = false }
                if voice, handoffPending { withheld = true }
                // A response for the spoken turn has ended. Its answer is the result from here on.
                if Self.terminal.contains(type) { voiceUnbacked = false }
                // The consumer will reject a call that comes before the new turn,
                // so speech has no work to interrupt.
                if let call = Call(outer), !seen.contains(call.id), !paused, !awaitingTurn || turnRead,
                   call.name == "act" || call.name == "look" {
                    queuedTools.append((call.id,call.action?.commands.count ?? 0))
                }
                if let error = event["error"] as? Object {
                    revokeTransport(Failure(log.safe(error["message"] as? String ?? "Live error")))
                }
                let packet = Received(outer,epoch:epoch,horizon:horizon,
                    heard:Self.terminal.contains(type) && !replyOwn ? max(replyKnew,trailed) : replyKnew,handoffRevision:handoffRevision,
                    unbacked:voice && (voiceUnbacked || speechPending),spoken:spokenDelegation,
                    receiptTurn:claimingReceipt || afterReceipt && !restoring,over:overWorkNow,older:older,
                    served:servedNow,count:since.count,total:since.total,trailed:trailed,
                    check:checkReply != nil && checkReply == (origin ?? responseID))
                if type == "response.completed" { pendingCompletion = packet }
                if Self.terminal.contains(type), let usage = response?["usage"] { unlogged.append((type,usage)) }
                queue.yield(packet)
            }
            queue.finish()
        } catch {
            revokeTransport(error)
            queue.finish(throwing:error)
        }
    }

    // Usage that has arrived and whose event still waits for a running tool. A connection can end first.
    private var unlogged = [(type: String, usage: Any)]()
    private func logUsage(_ type: String, _ usage: Any?) {
        if usage != nil, !unlogged.isEmpty { unlogged.removeFirst() }
        log.write("receive",["type":type,"usage":usage ?? Object()])
    }

    public func run(onReady: () async throws -> Void) async throws -> String {
        let (queue, sink) = AsyncThrowingStream<Received, Error>.makeStream()
        let reader = Task { await readEvents(sink) }
        defer {
            for row in unlogged { log.write("receive",["type":row.type,"usage":row.usage]) }
            unlogged = []
            reader.cancel()
            silence?.cancel()
            cancelRecovery("end")
            onResponseActivity?(false)
            if !spoke, let answered { onDelivered?(answered) }
        }
        // Track ownership in consumer order. The reader may already be on
        // another request when we process the terminal event for this one.
        var replyRevision: Int?, replyHost = false, replyTurn = 0
        var opening: Int?
        for try await packet in queue {
            guard !closed else { break }
            if pendingCompletion === packet { pendingCompletion = nil }
            let outer = packet.outer
            let event = outer["type"] as? String == "response.event" ? (outer["event"] as? Object ?? outer) : outer
            if let error = event["error"] as? Object {
                throw Failure(log.safe(error["message"] as? String ?? "Live error"))
            }
            if packet.epoch != epoch {
                if let call = Call(outer), seen.insert(call.id).inserted {
                    try interrupt(call.id,reason:pauseReason)
                }
                if let type = event["type"] as? String, Self.terminal.contains(type),
                   let usage = (event["response"] as? Object)?["usage"] {
                    logUsage(type,usage)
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
                queuedTools.removeAll { $0.id == call.id }
                guard !seen.contains(call.id) else { continue }
                silence?.cancel()
                if !paused && !awaitingTurn { hadTool = true }
                if let final = try await handle(call,horizon:packet.horizon,heard:packet.heard,check:packet.check) { return final }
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
                    logUsage(type,usage)
                }
                // Even a discarded response can have woken video after an
                // interruption. Leave a newer response's idle guard intact.
                if Self.terminal.contains(type), responseID == nil { onResponseActivity?(false) }
                continue
            }
            switch type {
            case "response.created":
                // A replaced response may never have reported its end here.
                hadTool = false
                answer = nil
                replyRevision = requestRevision
                replyHost = hostTurn
                replyTurn = heard.turn
                opening = nil
            case "session.started" where !started:
                try handshake(event)
                // Capture.start has already waited for the first complete frame.
                try await picture(initial:initialFrameReady)
                try await onReady()
            case "session.delegation.created":
                // The request's number, the live revision and a standing No move together, once.
                // The next risky action needs its own review.
                claimCheck()
                if packet.spoken, splitHeard(), !paused {
                    // A refusal or a completed app operation separates the
                    // two instructions. Use the words the delegation claimed.
                    if reviewInterrupted || packet.receiptTurn {
                        speechFragment = heard.words
                        taskText = speechFragment
                    }
                    owed = true
                    // The reply that follows an open result still serves the conversation.
                    requests.beginRequest(keepingContinuations:true)
                    onNewRequest?()
                }
                // A follow-up delegation may precede its transcript.
                delegated = !nextTurn && !speechFragment.isEmpty
                hearing = false
            case "session.input_transcript.delta", "session.output_transcript.delta":
                let delta = event["delta"] as? String ?? ""
                if type == "session.input_transcript.delta" { heardCount = packet.count; heardTotal = packet.total }
                // Punctuation trailing an earlier utterance cannot turn a watch into a request.
                if hostTurn && type == "session.input_transcript.delta" && !Self.hasWords(heard.words + heard.tail + delta) { continue }
                if type == "session.input_transcript.delta", packet.receiptTurn {
                    // Keep late words together through the older completion.
                    // Do not attach them to the answer or append them twice.
                    heard.apart = true
                    heard.last = heardCount
                    heard.tail = Self.shorten(heard.tail + delta,to:Self.copyLimit).text
                } else if type == "session.input_transcript.delta",
                          delegated || packet.over && (!nextTurn || hostTurn) || hostTurn && !Self.hasWords(delta) {
                    // The consumer may have finished the act by now. Preserve
                    // the request without changing the phase or issuing a turn.
                    if !hostTurn, !speechFragment.isEmpty || taskText.isEmpty {
                        speechFragment = keep(speechFragment + delta)
                        taskText = speechFragment
                    }
                    if hostTurn, userFrom == 0 { userFrom = packet.count }
                    heard.last = heardCount
                    // The check's own reply can end between two parts of one utterance.
                    if hostTurn, Self.hasWords(heard.words) { heard.words = Self.shorten(heard.words + delta,to:Self.copyLimit).text }
                    else { heard.tail = Self.shorten(heard.tail + delta,to:Self.copyLimit).text }
                    reportHeard()
                    // A result took these words along, or Live delegated them before their text came.
                    if packet.served || since.known >= packet.count { claimCheck() }
                } else if type == "session.input_transcript.delta", Self.hasWords(delta) || hearing && !delta.allSatisfy(\.isWhitespace) {
                    var resumed = false
                    defer { if resumed { handUnserved() } }
                    if paused {
                        guard onResumeSpeech?() == true else {
                            // They go out when the pause ends. The record of an open request has them now.
                            if Self.hasWords(heard.words), !heard.ended {
                                heard.last = heardCount
                                heard.words = Self.shorten(heard.words + delta,to:Self.copyLimit).text
                                reportHeard()
                            }
                            continue
                        }
                        foldUnsent()
                        resumed = true
                    }
                    // An acknowledgement while the previous answer is closing
                    // does not split the new request into two instructions.
                    if hostTurn, Self.hasWords(heard.words) { claimCheck(); hearing = true; spoken = "" }
                    if !hadTool, hearing, let replyRevision, replyRevision != requestRevision,
                       opening == packet.handoffRevision { spoken = "" }
                    // No response to the whole of this request has finished, so it is still one request.
                    if !hearing, spoken.isEmpty, heard.apart || reviewInterrupted { splitHeard() }
                    let joins = !hearing && spoken.isEmpty && !heard.ended && !reviewInterrupted && Self.hasWords(heard.words + heard.tail)
                    let start = joins ? heard.words + heard.tail : ""
                    hearRequest(delta,new:(!hearing || !spoken.isEmpty) && !joins)
                    if !hearing || !spoken.isEmpty {
                        opening = packet.handoffRevision
                        spoken = ""
                        hearing = true
                        speechFragment = start
                        requests.beginRequest(keepingAll:true)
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
                        requestCalls = 0
                        let turn = epoch
                        do {
                            // Live delegates speech itself. The frame supplies context only.
                            try await picture()
                            try checkTurn(turn)
                        } catch where epoch != turn && !closed { continue }
                    }
                } else if type == "session.input_transcript.delta", hearing || !heard.ended && Self.hasWords(heard.words) {
                    // A space can arrive by itself between words. Keep it for the next fragment, also in an open record.
                    if hearing { speechFragment = keep(speechFragment + delta) }
                    if Self.hasWords(heard.tail) { heard.tail += delta }
                    else { heard.words = Self.shorten(heard.words + delta,to:Self.copyLimit).text }
                } else if type == "session.output_transcript.delta", hearing {
                    // Live can answer directly, without creating a backend response.
                    spoken += delta
                    conversation?.voice(log.safe(spoken),backed:!packet.unbacked)
                    if packet.unbacked {
                        // No finished work stands behind this reply, so it is not shown as a result.
                        if !withheldLogged { log.write("local",["type":"voice_reply_withheld"]) }
                        withheldLogged = true
                    } else { onVoiceReply?(log.safe(spoken)) }     // Only a finished response closes the request.
                    nextTurn = true
                }
                log.write("receive", ["type": type, "delta": delta])
            case "response.output_text.done":
                answer = event["text"] as? String
                log.write("receive", ["type": type, "text": answer ?? ""])
            case "response.completed", "response.failed", "response.incomplete", "response.cancelled":
                let response = event["response"] as? Object
                logUsage(type,response?["usage"])
                guard type == "response.completed" else { throw Failure(type) }
                // A tool result or a rejected completion extends the same
                // request. Keep its ownership through the follow-up response.
                var continuing = hadTool
                defer { if !continuing { handoffOwner = nil } }
                let owner = replyRevision
                replyRevision = nil
                if !hadTool, let owner, packet.older || hearing && owner != requestRevision {
                    // The next utterance has already started. Closing the old
                    // answer here would drop its first words (including "do not").
                    // The reader may already have the rest after completion.
                    if responseID == nil { onResponseActivity?(false) }
                    since.serve(packet.heard)
                    since.cover(packet.trailed)
                    if answer.map(Self.hasWords) == true, replyTurn == heard.turn - 1 { heard.beforeEnd = Heard.answered }
                    handUnserved()
                    // Words discard no answer. It belongs to the request before them.
                    if let answer, let onAnswer, Self.hasWords(answer) {
                        let host = hostTurn
                        hostTurn = replyHost
                        answersEarlier = true
                        answeredDeclined = !replyHost && refusedRevision == owner
                        answeredWithheld = !replyHost && (refusedRevision == owner || withheldRevision == owner)
                        defer { hostTurn = host; answersEarlier = false; answeredDeclined = false; answeredWithheld = false }
                        onAnswer(log.safe(answer))
                    }
                    answer = nil
                    continue
                }
                let end = answer.map(Self.hasWords) == true ? Heard.answered : Heard.silent
                var reminds = false
                if !hadTool {
                    if speech?.locked == true, speech?.winner != nil {
                        requests.collapse(through:packet.horizon)
                    } else {
                        requests.acceptReply(through:packet.horizon)
                    }
                    // The reader may already have selected the next response.
                    if responseID == nil { onResponseActivity?(false) }
                    appReceipt = false
                    delegated = false
                    hearing = false
                    nextTurn = true
                    // After renewal the peer may have no local words for the
                    // cancelled request. Its final answer must leave overlapping
                    // speech for the next independent delegation to claim.
                    if !reviewInterrupted && !packet.receiptTurn { claimHeard() }
                    // Without its newest words it did not have the request, whose record stays open for the rest.
                    heard.ended = heard.last <= max(since.served,packet.heard,packet.trailed)
                    if heard.ended || heard.apart { heard.end = end }
                    // Saying nothing is an answer to speech. Do not ask again.
                    if speech?.settled == false, speech?.winner != nil {
                        silence?.cancel()
                        takeover = nil
                        speech?.settled = true
                    }
                }
                if !hadTool, let answer {
                    // Every tool result already told the model how its action ended, so its answer
                    // stands. Only an empty reply is asked again.
                    let declined = !hostTurn && refusedCurrent
                    // A typed follow-up can receive a successful response with
                    // a blank text item. Only retry an unanswered, tool-free turn.
                    // Leave silent watch checks and voice handoffs alone.
                    let blank = typedRevision == requestRevision && owed && !hostTurn && !declined &&
                        !withheldCurrent && !progress.acted && requestCalls == 0 &&
                        answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
                    if blank, !nudged {
                        log.write("local", ["type":"empty_reply"])
                        nudged = true
                        continuing = true
                        try text("The reply was empty. The user has no answer yet.")
                    } else if let onAnswer {
                        nudged = false
                        reminds = !blank && Self.hasWords(answer) && reminderDue && !since.more(than:max(packet.heard,packet.trailed))
                        reminding = reminds
                        defer { reminding = false }
                        answeredEarlier = hostTurn ? nil : progress.reviewed.earlier(requestRevision)
                        progress.reviewed.answered()
                        progress.reset()
                        repetitions = Repetitions()
                        owed = false
                        answeredDeclined = declined
                        answeredWithheld = withheldCurrent && !hostTurn
                        defer { answeredDeclined = false; answeredWithheld = false; answeredEarlier = nil }
                        onAnswer(blank ? "I didn’t get an answer to that question." : log.safe(answer))
                    } else { return log.safe(answer) }
                }
                // Saying nothing is an answer too. These words are closed, whatever ends the connection later.
                if !hadTool, !continuing {
                    toldWords = ""
                    since.serve(heard.ended ? max(packet.heard,packet.trailed) : packet.heard)
                    since.cover(packet.trailed)
                    if !hostTurn, end == Heard.silent, heard.ended || typedRevision == requestRevision { conversation?.endedInSilence() }
                    // Covered in full, so nobody hands them over. They are a request in the record all the same.
                    if heard.apart, !Self.hasWords(since.fresh), splitHeard() {
                        heard.ended = true
                        heard.end = end
                        taskText = heard.words.trimmingCharacters(in:.whitespacesAndNewlines)
                        requests.beginRequest(keepingAll:true)
                    }
                    if answer == nil, !hostTurn {
                        silentRevision = requestRevision
                        if typedRevision != requestRevision { owed = false }
                    }
                    handUnserved()
                }
                hadTool = false
                answer = nil
                if reminds, !closed, !paused { try await remind() }
            default: break
            }
        }
        throw Failure(Self.closedMessage)
    }
}
