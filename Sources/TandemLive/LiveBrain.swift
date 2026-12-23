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
    private let confirm: (String) async -> Bool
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
    public var onAct: (() -> Void)?
    public var onResumeSpeech: (() -> Bool)?

    // A takeover ends the right to act on any previous frame. The transport,
    // conversation, call deduplication and session log live until explicit Stop.
    public private(set) var paused = false
    private var epoch = 0
    private var awaitingTurn = false
    private var turnRead = false   // Words that will end awaitingTurn are queued.
    private var latestFrame: String?
    private var taskText = ""
    private var pausedTask: String?
    private var takeover: Object?   // Repeated by a silence retry until the model responds.
    // Experiment. Without it, look ignores change_ms.
    // It takes the time limit and the frame that may serve as the baseline.
    package var observe: ((Int, String?) async throws -> ScreenChange)?
    private var watching: (call: String, start: ContinuousClock.Instant)?
    private var watched = false        // Once set, every act must cite the newest frame.
    private var settledFrame: String?  // The last frame, if settled and nothing has happened since.
    private var ended = false          // No more events will arrive.
    // What Tandem sent of a type command that physical input interrupted. It
    // expires with the takeover note. The log receives only the count.
    package var interruptedText: () -> String = { "" }
    private static let typedTail = 24   // Characters
    private var typed: (count: Int, tail: String)?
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
        if let old = responseID, old != id { retired.insert(old) }
        responseID = id
    }
    private func receipt() -> Object {
        let now = postingCounts()
        return ["posted_characters": now.characters - baseline.characters,
                "posted_events": now.events - baseline.events,
                "screen_checked":false,
                "note":"Counts are input posted for this tool, not verified edits. The screen has not been checked since. Inspect a new frame before describing progress or continuing. Previous approvals expired."]
    }
    // A quiet recheck keeps the request, whereas an explicit follow-up
    // displaces it even if the old response has not been assigned an ID yet.
    private var requestRevision = 0
    // heard: the user spoke after this create.
    // replacement: a silence retry, sent in place of earlier creates of its turn.
    private struct Pending {
        let epoch: Int, request: Int, serial: Int, replacement: Bool
        let continuing: Bool       // Follows a tool result, which Live never delegates.
        var heard = false
    }
    private var creates = 0
    private var horizon = 0         // Newest create when the current response began.
    private var ambiguous = false   // Creates were collapsed, so late answers have no entry.
    private var awaitingIDs = [Pending]()
    private var claims = [String:Pending]()   // Delegated, but not created yet.
    private var pairs = [String:Bool]()       // Every known ID, true if a client create asked for it.
    private var announced = Set<String>()
    private var unnamedSpeech = false
    private var wordsHeard = false            // Since the last spoken turn, recovery or typed request.
    private var wordless = Set<String>()      // Delegated with nothing said and nothing asked.
    private var early: String?                // The newest of them, until its response begins.
    private var cancelledResponses = Set<String>()
    private var cancellationEvents = Set<String>()
    public var currentRequest: String { log.safe(taskText) }

    @discardableResult public func pause(reason: String = "user_input") throws -> String {
        guard !closed, !paused else { return pausedTask ?? "" }
        cancelRecovery(reason)
        endWatch(reason)
        settledFrame = nil
        epoch += 1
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
        unnamedSpeech = false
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
            try cancelResponse()
            for id in announced { try cancelResponse(id) }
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
        guard !closed, !paused, awaitingTurn, pausedTask != nil else { return }
        try chargeCall()
        let turn = epoch
        try await picture()
        try checkTurn(turn)
        guard awaitingTurn else { return }
        awaitingTurn = false
        nextTurn = false
        try requestAfterResult("quiet",continuing:false)
    }

    // Returns whether words were waiting to be sent.
    @discardableResult package func cancelRecovery(_ reason: String) -> Bool {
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
        speech?.words = String((heard + delta).prefix(2048))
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
            requestRevision += 1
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
        if !words.isEmpty { state += "The user's new request\(speech.complete ? "" : " so far"), in their words: “\(words)” " }
        state += "Act on those words. Continue earlier work only if they ask for it. If they ask to stop, call stop. If they are unclear, ask. Check this new frame. No prior approval carries over."
        return ["previous_request":speech.goal ?? "", "posted_characters":speech.posted,
                "current_request":speech.complete ? words : log.safe(taskText), "state":state]
    }

    // One response answers a spoken turn. A late delegation, a duplicate or an
    // answer to a replaced create must not act as well. Responses to the
    // winner's own tool results are matched to newer creates and pass.
    private func losesTurn(_ id: String, _ issued: Pending?) -> Bool {
        guard let turn = speech, turn.locked else { return false }
        if let issued, !isCurrent(issued) { return false }
        guard let winner = turn.winner else {
            cancelRecovery("response")
            speech?.winner = id
            return false
        }
        return winner != id && (issued?.serial ?? 0) <= turn.request ?? 0
    }

    private func chargeCall() throws {
        guard requestCalls < 48 else { throw SessionIssue.toolLimit }
        requestCalls += 1
    }

    private func cancelResponse(_ named: String? = nil) throws {
        guard let id = named ?? responseID, cancelledResponses.insert(id).inserted else { return }
        let token = UUID().uuidString
        cancellationEvents.insert(token)
        try send(["type":"response.cancel", "event_id":token, "response_id":id])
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
        let turn = epoch
        try checkTurn(turn)
        cancelRecovery("typed")
        if let id = watching?.call {
            endWatch("typed")
            activeTool?.cancel()
            try interrupt(id,reason:"typed")
        }
        // Typed words replace the spoken ones, including in the note.
        if speech?.settled == false { speech?.words = request; speech?.complete = true }
        else { speech = nil }
        requestRevision += 1
        wordsHeard = false
        early = nil
        selectResponse(nil)
        followUpDuringTool = false
        delegated = false
        interruptedSpeechEpoch = nil
        baseline = postingCounts()
        taskText = String(request.prefix(2048))
        takeover = nil
        typed = nil
        speechFragment = ""
        completedCommands = 0
        requestCalls = 0
        nextTurn = false
        hearing = false
        try await picture()
        try checkTurn(turn)
        awaitingTurn = false
        speech = nil
        try text(request)
    }
    public var events: AsyncStream<Data> { transport.events }

    public init(transport: any Brain, log: any SessionLog,
                silenceDelay: Duration = .seconds(20),
                settle: @escaping () async throws -> Bool = { true },
                capture: @escaping () throws -> Snapshot,
                execute: @escaping (Act, Bool) async throws -> BatchResult,
                confirm: @escaping (String) async -> Bool) {
        self.silenceDelay = silenceDelay
        self.transport = transport
        self.log = log
        self.settle = settle
        self.capture = capture
        self.execute = execute
        self.confirm = confirm
    }

    public func connect(key: String) async throws { try await transport.connect(key: key) }
    public func send(_ event: Object) throws {
        guard !closed else { throw CancellationError() }
        try transport.send(event)
    }
    public func close() {
        guard !closed else { return }
        cancelRecovery("end")
        endWatch("end")
        silence?.cancel()
        typed = nil
        closed = true
        activeTool?.cancel()
        transport.close()
    }

    nonisolated public static func risky(_ text: String) -> Bool {
        text.range(of: #"(?i)\b(send|delete|erase|pay|purchase|submit|buy|trash|transfer)\b|发送|删除|支付"#,
                   options: .regularExpression) != nil
    }

    public func text(_ request: String) throws {
        let item: Object = ["type": "message", "role": "user", "content": [["type": "input_text", "text": request]]]
        try send(["type": "response.item.create", "event_id": UUID().uuidString, "item": item])
        try respond()
    }

    private func respond(replacing: Bool = false, continuing: Bool = false) throws {
        try send(["type": "response.create", "event_id": UUID().uuidString])
        creates += 1
        awaitingIDs.append(Pending(epoch:epoch,request:requestRevision,serial:creates,replacement:replacing,continuing:continuing))
        if !continuing, speech?.winner == nil { speech?.request = creates }
        onResponseActivity?(true)
    }

    private static func tag(_ id: String) -> String {
        SHA256.hash(data:Data(id.utf8)).prefix(3).map { String(format:"%02x",$0) }.joined()
    }

    private func logPair(_ type: String, _ id: String?, _ matched: Bool) {
        var row: Object = ["type":type,"matched_create":matched]
        if let id { row["response_tag"] = Self.tag(id) }
        log.write("receive",row)
    }

    private func isCurrent(_ entry: Pending) -> Bool {
        entry.epoch == epoch && entry.request == requestRevision
    }

    // Some creates are never answered, and a leftover entry would shift every
    // later pairing. Drop one only when its own turn was answered: by a response
    // to its retry, or by an accepted tool call. Entries from an earlier epoch or request
    // stay, so their responses are still recognised and retired.
    private func collapse(through serial: Int) {
        let before = awaitingIDs.count
        awaitingIDs.removeAll { isCurrent($0) && ($0.serial <= serial || $0.replacement) }
        if awaitingIDs.count < before { ambiguous = true }
    }

    // Live delegates a typed create too, before that response is created. The
    // event does not say whether text or speech caused it. Words heard since the
    // create mean speech: leave the entry for the create's own response.
    private func pairDelegation(_ id: String?) -> Bool {
        if let id, let known = pairs[id] { return known }
        let spoken = awaitingIDs.contains(where:\.heard)
        if spoken {
            for i in awaitingIDs.indices { awaitingIDs[i].heard = false }
            if id == nil { unnamedSpeech = true }
        }
        guard let id else { return false }
        announced.insert(id)
        if !spoken, !awaitingIDs.isEmpty { claims[id] = awaitingIDs.removeFirst() }
        pairs[id] = claims[id] != nil
        return claims[id] != nil
    }

    // Live can delegate again with nothing said. Without words or a client
    // create there is no request, so the response may not act, answer or stop.
    private func retireWordless(_ id: String) {
        pairs[id] = false
        retired.insert(id)
        wordless.insert(id)
        early = id
        log.write("local",["type":"delegation_retired","reason":"no_words","response_tag":Self.tag(id)])
    }

    // A delegation can precede its transcript. Words heard before its response
    // begins restore it.
    private func hearWords() {
        typed = nil
        wordsHeard = true
        guard let id = early else { return }
        early = nil
        wordsHeard = false
        wordless.remove(id)
        retired.remove(id)
        announced.insert(id)
        cancelRecovery("delegation")
        followUpDuringTool = toolOutstanding && responseID != id
        selectResponse(id)
    }

    private func pairResponse(_ id: String) -> Pending? {
        announced.remove(id)
        var entry = claims.removeValue(forKey:id)
        if entry == nil, pairs[id] == nil {
            if !unnamedSpeech, !awaitingIDs.isEmpty { entry = awaitingIDs.removeFirst() }
            unnamedSpeech = false
            pairs[id] = entry != nil
        }
        if let entry, isCurrent(entry), let retry = awaitingIDs.last(where:{ $0.replacement && isCurrent($0) }) {
            collapse(through:retry.serial)
        }
        return entry
    }

    // Arm only after returning a tool result or a recheck. The previous response's
    // completion is bookkeeping. The next one's creation disarms it: a slow
    // response still needs the frame it was given.
    private func requestAfterResult(_ id: String, continuing: Bool = true) throws {
        try respond(continuing:continuing)
        silence?.cancel()
        let deadline = clock.now + silenceDelay
        silence = Task { [weak self, clock] in
            do { try await clock.sleep(until:deadline) } catch { return }
            guard let self, !self.closed, !Task.isCancelled else { return }
            self.log.write("local", ["type":"silence_retry", "call_id":id])
            let turn = self.epoch
            do {
                if self.takeover != nil { try await self.picture() }
                try self.respond(replacing:true)
                try await clock.sleep(until:clock.now + self.silenceDelay)
                // Neither create was answered. Let the idle rules apply again.
                if !Task.isCancelled, self.responseID.map(self.retired.contains) ?? true { self.onResponseActivity?(false) }
            } catch where Task.isCancelled || turn != self.epoch { return }
            catch {
                self.log.write("local", ["type":"retry_error", "reason":self.log.safe(String(describing:error))])
                self.close()
            }
        }
    }

    nonisolated static func requiresConfirmation(_ chord: [String]) -> Bool {
        guard chord.contains("cmd") || chord.contains("rightcmd") else { return false }
        return ["return","delete","forwarddelete"].contains(chord.last ?? "")
    }

    private func picture(_ call: Call? = nil, result: BatchResult = BatchResult([]),
                         act: Act? = nil, approved: Bool = false, initial: Bool = false,
                         seen: ScreenChange? = nil) async throws {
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
        progress.observe(result, act: act, frame: shot.frame.id, stable: stable,
                         approved: approved, look: call?.name == "look")
        payload["screen_changing"] = !stable
        payload["change"] = seen?.outcome.rawValue
        if repetitions.record(commands, screen: shot.fingerprint) {
            payload["repeated_action"] = true
            payload["note"] = "Three identical actions without a screen change. Stop and reassess."
        }
        payload["frame_id"] = shot.frame.id
        payload["type"] = call == nil ? "frame" : "result"
        latestFrame = shot.frame.id
        settledFrame = stable ? shot.frame.id : nil
        if epoch > 0 {
            if call == nil, speech?.settled == false {
                if let pausedTask { speech?.goal = pausedTask }
                takeover = speech.map(speechNote)
                pausedTask = nil
            } else if let pausedTask, call == nil {
                let current = log.safe(taskText)
                var state = "The user paused Tandem by using the Mac. Input is now quiet. Continue the request: check this new frame, since work may already be complete. Keep all user edits and finish only what is still missing. Ask only if continuing is unsafe or unclear. No prior approval carries over."
                takeover = ["previous_request":pausedTask]
                if current != pausedTask {
                    takeover?["current_request"] = current
                    state += " The user has since made a new request. Follow it where the two differ."
                }
                takeover?["state"] = state
                self.pausedTask = nil
            }
            if call == nil { payload["takeover"] = takeover }
        }
        if let call { payload["call_id"] = call.id }
        if call == nil, let typed, var note = takeover {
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
        try chargeCall()
        if (epoch > 0 || ambiguous || watched) && call.name == "act" &&
            (latestFrame == nil || call.action?.frame_id != latestFrame) {
            try interrupt(call.id, reason:"stale_frame")
            try requestAfterResult(call.id)
            return nil
        }
        takeover = nil
        typed = nil
        speech?.settled = true
        collapse(through:horizon)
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
        if call.name == "act" || call.name == "look" { onAct?() }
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
            if let reason = progress.refusal(act) {
                let denied = BatchResult(Array(repeating: .stale, count: max(1, act.commands.count)), note: reason)
                try await picture(call, result: denied, act: act)
                try requestAfterResult(call.id)
                return nil
            }
            var approved = false
            let fields = try JSONSerialization.jsonObject(with: Data(call.arguments.utf8)) as? Object
            let risky = fields?["needs_confirmation"] as? Bool == true || act.commands.contains {
                guard case .key(let chord) = $0 else { return false }
                return Self.requiresConfirmation(chord)
            }
            var result = risky ? BatchResult([.confirm]) : try await execute(act, false)
            try checkTurn(turn)
            if result.results.contains(.confirm) {
                log.write("local", ["type": "needs_confirmation", "call_id": call.id])
                cancelRecovery("confirmation")
                confirming = true
                defer { confirming = false }
                // Never ask about a redacted substitute and execute different text.
                let allowed: Bool
                if log.safe(call.arguments) == call.arguments { allowed = await confirm(call.arguments) }
                else { allowed = false }
                try checkTurn(turn)
                log.write("local", ["type": "decision", "allowed": allowed, "call_id": call.id])
                guard allowed, !closed else {
                    // Refusal is terminal. Do not send another image or wait for a reply.
                    close()
                    return "REFUSED"
                }
                approved = true
                defer { onApprovedBatchEnd?() }
                result = try await execute(act, true)
                try checkTurn(turn)
            }
            completedCommands += result.results.filter { $0 == .ok }.count
            try await picture(call, result: result, act: act, approved: approved)
            if result.results.contains(.interrupted) { return "INTERRUPTED" }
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
        init(_ outer: Object, epoch: Int, startsSpeech: Bool = false, horizon: Int = 0) {
            self.outer = outer
            self.horizon = horizon
            self.epoch = epoch
            self.startsSpeech = startsSpeech
        }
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

    // Live can trail a delegation with punctuation or whitespace.
    nonisolated private static func hasWords(_ delta: String) -> Bool {
        delta.contains { !$0.isWhitespace && !$0.isPunctuation }
    }

    private func observeSpeech(_ type: String, event: Object) throws -> Bool {
        let marker = Self.speechMarkers.contains(type)
        guard marker || type == "session.input_transcript.delta" else { return false }
        let working = !paused && toolOutstanding
        let delta = marker ? "" : event["delta"] as? String ?? ""
        // An interruption opens its turn below, before its own words are added.
        defer { if !marker { hear(delta) } }
        if marker {
            if let id = event["event_id"] as? String, !seenMarkers.insert(id).inserted { return false }
            if !working { return true }
        } else {
            // A queued or running tool already establishes the handoff,
            // including typed requests and automatic rechecks.
            guard Self.hasWords(delta) else { return false }
            hearWords()
            for i in awaitingIDs.indices { awaitingIDs[i].heard = true }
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
                guard let outer = try JSONSerialization.jsonObject(with:data) as? Object else { continue }
                let event = outer["type"] as? String == "response.event" ? (outer["event"] as? Object ?? outer) : outer
                let type = event["type"] as? String ?? ""
                if !type.isEmpty && !Self.handled.contains(type) {
                    log.write("receive",["type":log.safe(type)])
                }
                let response = event["response"] as? Object
                let id = response?["id"] as? String ?? event["response_id"] as? String
                    ?? outer["response_id"] as? String
                // Live wraps a serial sequence in response.event. Item and
                // text deltas often omit the ID between created and completed.
                if type == "session.delegation.created" {
                    let delegated = (event["delegation"] as? Object)?["response_id"] as? String
                    let known = delegated.map { pairs[$0] != nil } ?? false
                    if let delegated, !known, let turn = speech, turn.locked, turn.winner != nil,
                       awaitingIDs.first?.continuing != false {
                        pairs[delegated] = false
                        logPair(type,delegated,false)
                        retired.insert(delegated)
                        try cancelResponse(delegated)
                        continue
                    }
                    // Live never delegates a create that follows a tool result.
                    if let delegated, !known, !wordsHeard, awaitingIDs.allSatisfy(\.continuing) {
                        logPair(type,delegated,false)
                        retireWordless(delegated)
                        continue
                    }
                    let matched = pairDelegation(delegated)
                    logPair(type,delegated,matched)
                    if !known && !matched {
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
                   let id, retired.contains(id), claims[id] == nil {
                    // Attribute the unnamed output that follows, so it is dropped.
                    let unasked = type == "response.created" && wordless.remove(id) != nil
                    if unasked {
                        if early == id { early = nil }
                        logPair(type,id,false)
                        try cancelResponse(id)
                    }
                    if type == "response.created", cancelledResponses.contains(id), speech != nil || unasked {
                        displaced = responseID
                        responseID = id
                    }
                    continue
                }
                if type == "response.created", let id {
                    // A client create may not have an ID yet at pause time.
                    let new = pairs[id] == nil || announced.contains(id)
                    let issued = pairResponse(id)
                    horizon = creates
                    logPair(type,id,pairs[id] == true)
                    let running = responseID
                    // Do not retire a spoken delegation that is still waiting its turn.
                    if let next = responseID, announced.contains(next) { responseID = id } else { selectResponse(id) }
                    if let issued {
                        if issued.request != requestRevision { retired.insert(id) }
                        if paused || issued.epoch != epoch || retired.contains(id) { try cancelResponse() }
                    } else if paused { try cancelResponse() }
                    if !paused, !retired.contains(id), losesTurn(id,issued) {
                        retired.insert(id)
                        try cancelResponse()
                        if let running, running != id, !cancelledResponses.contains(running) {
                            retired.remove(running)
                            displaced = running
                        }
                    }
                    // The turn has its response, however slow. Do not ask again.
                    if new || issued != nil, !paused, !retired.contains(id), !cancelledResponses.contains(id) { silence?.cancel() }
                } else if type == "response.in_progress", responseID == nil, let id {
                    selectResponse(id)
                    if paused { try cancelResponse() }
                }
                let startsSpeech = try observeSpeech(type,event:event)
                if Self.speechMarkers.contains(type) {
                    if startsSpeech { queue.yield(Received(outer,epoch:epoch,startsSpeech:true)) }
                    continue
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
                    if let origin = id ?? responseID, retired.contains(origin) || origin != responseID {
                        if seen.insert(call.id).inserted { try interrupt(call.id,reason:"stale_response") }
                    } else { try stopRequest(call) }
                    continue
                }
                if type.hasPrefix("response.") {
                    let current = id ?? responseID
                    if Self.terminal.contains(type), let current {
                        retired.insert(current)
                        announced.remove(current)
                        if current == responseID {
                            responseID = displaced.flatMap { retired.contains($0) ? nil : $0 }
                            displaced = nil
                        }
                    }
                    if let current, cancelledResponses.contains(current) {
                        if let usage = response?["usage"] { log.write("receive",["type":type,"usage":usage]) }
                        if let call = Call(outer), seen.insert(call.id).inserted { try interrupt(call.id) }
                        continue
                    }
                }
                if !paused, ["session.delegation.created","response.created","response.in_progress"].contains(type) {
                    onResponseActivity?(true)
                }
                if type == "session.input_transcript.delta",
                   !(event["delta"] as? String ?? "").trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { turnRead = true }
                // The consumer will reject a call that comes before the new turn,
                // so speech has no work to interrupt.
                if let call = Call(outer), !seen.contains(call.id), !paused, !awaitingTurn || turnRead,
                   call.name == "act" || call.name == "look" {
                    queuedTools.insert(call.id)
                }
                queue.yield(Received(outer,epoch:epoch,horizon:horizon))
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
        }
        for try await packet in queue {
            guard !closed else { break }
            let outer = packet.outer
            let event = outer["type"] as? String == "response.event" ? (outer["event"] as? Object ?? outer) : outer
            if let error = event["error"] as? Object {
                // A completion can race our cancellation. Ignore only an
                // error correlated with our own cancelled response.
                if let token = (error["client_event_id"] ?? event["client_event_id"] ?? error["event_id"]) as? String,
                   cancellationEvents.remove(token) != nil {
                    log.write("local",["type":"cancel_rejected","reason":log.safe(error["message"] as? String ?? "")])
                    continue
                }
                throw Failure(log.safe(error["message"] as? String ?? "Live error"))
            }
            if packet.epoch != epoch {
                let speech = interruptedSpeechEpoch == packet.epoch
                if speech, event["type"] as? String == "session.input_transcript.delta",
                   let delta = event["delta"] as? String {
                    // The reader interrupted a queued tool before its original
                    // transcript reached this consumer. Keep the text only.
                    taskText += delta.prefix(2048 - taskText.count)
                    pausedTask = log.safe(taskText)
                }
                if let call = Call(outer), seen.insert(call.id).inserted {
                    try interrupt(call.id,reason:speech ? "speech" : "user_input")
                }
                if let usage = (event["response"] as? Object)?["usage"] {
                    log.write("receive",["type":event["type"] as? String ?? "usage","usage":usage])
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
            if (paused || awaitingTurn) && type != "session.input_transcript.delta" {
                if let usage = (event["response"] as? Object)?["usage"] {
                    log.write("receive",["type":type,"usage":usage])
                }
                // Even a discarded response can have woken video after an
                // interruption. Leave a newer response's idle guard intact.
                if Self.terminal.contains(type), responseID == nil { onResponseActivity?(false) }
                continue
            }
            switch type {
            case "session.started" where !started:
                started = true
                log.write("receive", ["type": type])
                // Capture.start has already waited for the first complete frame.
                try await picture(initial:initialFrameReady)
                try await onReady()
            case "session.delegation.created":
                // A follow-up delegation may precede its transcript.
                delegated = !nextTurn && !speechFragment.isEmpty
                hearing = false
            case "session.input_transcript.delta", "session.output_transcript.delta":
                let delta = event["delta"] as? String ?? ""
                if delegated && type == "session.input_transcript.delta" {
                    // The consumer may have finished the act by now. Preserve
                    // the request without changing the phase or issuing a turn.
                    if !speechFragment.isEmpty || taskText.isEmpty {
                        speechFragment += delta.prefix(2048 - speechFragment.count)
                        taskText = speechFragment
                    }
                } else if type == "session.input_transcript.delta", !delta.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                    if paused && onResumeSpeech?() != true { continue }
                    let followUp = interruptedSpeechEpoch != nil
                    if followUp {
                        interruptedSpeechEpoch = nil
                        speechFragment = taskText
                        if speechFragment.count < 2048, speechFragment.last?.isWhitespace == false,
                           delta.first?.isLetter == true || delta.first?.isNumber == true {
                            speechFragment += " "
                        }
                        hearing = true
                    } else if !hearing || !spoken.isEmpty {
                        spoken = ""
                        hearing = true
                        speechFragment = ""
                        requestRevision += 1
                        completedCommands = 0
                    }
                    awaitingTurn = false
                    speechFragment += delta.prefix(2048 - speechFragment.count)
                    taskText = speechFragment
                    onSpeech?()
                    if nextTurn {
                        nextTurn = false
                        if followUp { try chargeCall() } else { requestCalls = 0 }
                        let turn = epoch
                        do {
                            // Live delegates speech itself. The frame supplies context only.
                            try await picture()
                            try checkTurn(turn)
                        } catch where epoch != turn && !closed { continue }
                    }
                } else if type == "session.input_transcript.delta", hearing, speechFragment.count < 2048 {
                    speechFragment += delta.prefix(2048 - speechFragment.count)
                } else if type == "session.output_transcript.delta", hearing {
                    // Live can answer directly, without creating a backend response.
                    interruptedSpeechEpoch = nil
                    spoken += delta
                    onVoiceReply?(log.safe(spoken))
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
                if !hadTool {
                    // The reader may already have selected the next response.
                    if responseID == nil { onResponseActivity?(false) }
                    delegated = false
                    hearing = false
                    nextTurn = true
                    // Saying nothing is an answer to speech. Do not ask again.
                    if speech?.settled == false, speech?.winner != nil {
                        silence?.cancel()
                        takeover = nil
                        speech?.settled = true
                    }
                }
                if !hadTool, let answer {
                    if !nudged, let problem = progress.problem {
                        log.write("local", ["type":"completion_rejected", "reason":problem])
                        nudged = true
                        try text("Completion check: " + problem)
                    } else if let onAnswer {
                        nudged = false
                        progress = Progress()
                        repetitions = Repetitions()
                        interruptedSpeechEpoch = nil
                        onAnswer(log.safe(answer))
                    } else { return log.safe(answer) }
                }
                hadTool = false
                answer = nil
            default: break
            }
        }
        throw Failure("Session closed")
    }
}
