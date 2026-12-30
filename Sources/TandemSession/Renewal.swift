import Foundation
import TandemCore
import TandemInput
import TandemLive

// Pieces that let a session outlive one connection. The service ends a
// connection near `expires_at` and connections can drop. There is no resume:
// a new connection starts from text only and has no visual memory. These
// types decide when to renew, what to tell the new connection and which
// actions must not run twice. The session loop wires them in.

// MARK: Effect ledger

/// The record of what Tandem tried to do to the Mac. An effect whose result
/// never reached the model is uncertain after a connection loss. The same work
/// is refused once so the model looks at a fresh screenshot first.
package struct EffectLedger: Sendable {
    package static let capacity = 64
    package static let noteLimit = 2_000          // Characters in uncertainNote()
    package static let typedTail = 24             // Same rule as LiveBrain
    private static let noteEntries = 12
    private static let taskLimit = 60

    package enum State: Equatable, Sendable {
        case begun        // Dispatched, no result yet.
        case finished     // Result known here. Nothing shows yet that the model received it.
        case delivered    // The model received the result.
        case noEffect     // Nothing was posted, or the act only waits.
        case uncertain    // The connection ended before the model saw a result.
        case reviewed     // Refused once after the loss. The model was told to look.
    }

    package struct Entry: Sendable {
        package let callID: String
        package let commands: [Command?]
        package let task: String?
        package let needsApproval: Bool
        package let epoch: Int
        package var state: State
        package var statuses: [String]?
        package var postedCharacters: Int?
        var focusedTextField = false
        package var approvalRenewed = false
        package var heldBy: String?   // The refusal, until the model shows it has it.
    }

    package enum Verdict: Equatable, Sendable {
        case allow
        /// Do not dispatch. Return the note to the model as the act's result.
        case refuse(String)
        /// Dispatch only after a fresh, explicit Yes for this exact act.
        /// Never reuse an approval from before the loss.
        case requireApproval(String)
    }

    package private(set) var entries: [Entry] = []
    private var epoch = 0

    package init() {}

    /// Call just before a batch is dispatched.
    package mutating func begin(callID: String, act: Act, task: String?, needsApproval: Bool = false) {
        let acts = act.commands.contains { command in
            guard let command else { return false }
            if case .wait = command { return false }
            return true
        }
        entries.append(Entry(callID: callID, commands: act.commands, task: task, needsApproval: needsApproval,
                             epoch: epoch, state: acts ? .begun : .noEffect))
        trim()
    }

    /// Call when the executor returns. A result that arrives after a loss is
    /// recorded but the entry stays uncertain: the model never saw it.
    package mutating func finish(callID: String, result: BatchResult) {
        guard let index = entries.lastIndex(where: { $0.callID == callID && $0.statuses == nil }) else { return }
        entries[index].statuses = result.results.map(\.status)
        entries[index].postedCharacters = result.posted_characters
        if let click = result.click {
            entries[index].focusedTextField = ["AXTextField","AXTextArea"].contains(click.role)
        }
        let none = result.results.allSatisfy {
            $0.status == "skipped" || $0.status == "needs_confirmation" || $0.code == "invalid_command"
        }
        switch entries[index].state {
        case .begun: entries[index].state = none ? .noEffect : .finished
        case .uncertain where none: entries[index].state = .noEffect
        default: break
        }
    }

    /// Call once the service has shown, on the current connection, that it has the
    /// result. Sending it is not enough: a queued message is lost if the peer closes.
    package mutating func delivered(callID: String) {
        for index in entries.indices where entries[index].heldBy == callID { entries[index].heldBy = nil }
        guard let index = entries.lastIndex(where: { $0.callID == callID && $0.epoch == epoch }),
              entries[index].state == .finished else { return }
        entries[index].state = .delivered
    }

    /// Call when the connection ends for any reason other than Stop.
    package mutating func connectionLost() {
        for index in entries.indices
            where [.begun, .finished].contains(entries[index].state) || entries[index].heldBy != nil {
            entries[index].state = .uncertain
            entries[index].heldBy = nil
            entries[index].approvalRenewed = false
        }
        epoch += 1
    }

    /// What an act does, whatever its shape: no waits, and text typed in a row is one text.
    private static func work(_ commands: [Command?]) -> [Command?] {
        var steps: [Command?] = []
        for command in commands {
            switch command {
            case .wait?, .type("")?: continue
            case .type(let more)?:
                guard case .type(let text)?? = steps.last else { fallthrough }
                steps[steps.count - 1] = .type(text + more)
            default: steps.append(command)
            }
        }
        return steps
    }

    /// True if `commands` start by doing everything `part` does. The last text may go on.
    private static func covers(_ commands: [Command?], _ part: [Command?]) -> Bool {
        let whole = work(commands), part = work(part)
        guard let last = part.last, whole.count >= part.count,
              whole.prefix(part.count - 1) == part.dropLast() else { return false }
        if case .type(let text)? = whole[part.count - 1], case .type(let start)? = last { return text.hasPrefix(start) }
        return whole[part.count - 1] == last
    }

    /// Call before dispatching any act. A refusal is returned as the result of `callID`.
    package mutating func check(act: Act, callID: String = "") -> Verdict {
        let matches = entries.indices.filter {
            [.uncertain, .reviewed].contains(entries[$0].state)
                && (Self.covers(act.commands, entries[$0].commands) || Self.covers(entries[$0].commands, act.commands))
        }
        guard !matches.isEmpty else { return .allow }
        // A shorter leading part of an approved act is not that act.
        let blocked = matches.contains {
            entries[$0].needsApproval && !entries[$0].approvalRenewed && Self.covers(act.commands, entries[$0].commands)
        }
        let approvalLine = " It needed approval. The earlier approval is void, so it needs a new approval from the user."
        if matches.contains(where: { entries[$0].state == .uncertain }) {
            for index in matches where entries[index].state == .uncertain {
                entries[index].state = .reviewed
                entries[index].heldBy = callID
            }
            return .refuse("All or part of this action may already have happened before the connection dropped. "
                + "Look at the fresh screenshot and decide from what is on screen. Send it again only if it is still needed."
                + (blocked ? approvalLine : ""))
        }
        if blocked {
            return .requireApproval("This action ran before the connection dropped and its result is unknown."
                + approvalLine)
        }
        return .allow
    }

    /// Call after the user gives a fresh Yes for this exact act. It covers what the act repeats.
    package mutating func approved(act: Act) {
        for index in entries.indices where entries[index].needsApproval && Self.covers(act.commands, entries[index].commands) {
            entries[index].approvalRenewed = true
        }
    }

    // A peer can rotate between a successful edit and the next model call.
    // Keep duplicate protection for the edit. A fresh review still has to
    // read back the addressed draft. Never waive an uncertain activation.
    package var blocksTimedSend: Bool {
        entries.contains { entry in
            guard entry.state == .uncertain else { return false }
            guard !entry.needsApproval, let statuses = entry.statuses,
                  statuses.count == entry.commands.count, statuses.allSatisfy({ $0 == "succeeded" })
            else { return true }
            var steps = entry.commands[...]
            if case .click(_,_,.left,1)?? = steps.first, entry.focusedTextField { steps = steps.dropFirst() }
            if steps.first == .key(["cmd","a"]) { steps = steps.dropFirst() }
            guard steps.count == 1, case .type(let text)?? = steps.first,
                  !text.isEmpty else { return true }
            // Bridge can only complete a multiline edit by pasting into a
            // readable editor and verifying the result. Embedded paragraph
            // breaks are text. A distinct Return command is still an effect.
            let disallowed = CharacterSet.controlCharacters.subtracting(CharacterSet(charactersIn:"\r\n"))
            return text.rangeOfCharacter(from:disallowed) != nil || text.last?.isNewline == true
        }
    }

    /// Plain text for the new connection. Kinds and counts only, a short tail
    /// of typed text and no coordinates.
    package func uncertainNote() -> String? {
        let open = entries.filter { $0.state == .uncertain }
        guard !open.isEmpty else { return nil }
        var ran: [String] = [], unknown: [String] = []
        for entry in open.prefix(Self.noteEntries) {
            var line = ""
            if let task = entry.task, !task.isEmpty {
                let short = task.count > Self.taskLimit ? String(task.prefix(Self.taskLimit)) + "…" : task
                line += "Task “\(short)”: "
            }
            line += Self.describe(entry)
            if entry.needsApproval { line += " It needed approval, which is now void." }
            if entry.statuses == nil { unknown.append(line) } else { ran.append(line) }
        }
        var lines: [String] = []
        for (lead, group, ask) in [
            ("Ran on this Mac; you may not have received the result:", ran, "Look at the new screenshot before repeating."),
            ("Outcome unknown, even to this Mac:", unknown, "Look at the new screenshot and do only what is still missing."),
        ] where !group.isEmpty {
            lines.append(([lead] + group + [ask]).joined(separator: group.count > 1 ? "\n" : " "))
        }
        if open.count > Self.noteEntries { lines.append("And \(open.count - Self.noteEntries) more like these.") }
        var note = lines.joined(separator: "\n")
        if note.count > Self.noteLimit { note = String(note.prefix(Self.noteLimit - 1)) + "…" }
        return note
    }

    private static func describe(_ entry: Entry) -> String {
        var parts: [String] = []
        var postedLeft = entry.postedCharacters
        for (index, command) in entry.commands.enumerated() {
            guard let command else { continue }
            var text: String
            switch command {
            case .type(let typed):
                let total = typed.count
                if let posted = postedLeft, posted < total {
                    let shown = String(typed.prefix(max(posted, 0)))
                    text = "typed \(posted) of \(total) characters"
                    if !shown.isEmpty { text += ", the posted part ending “\(tail(shown))”" }
                } else {
                    text = "typed \(total) characters ending “\(tail(typed))”"
                }
                postedLeft = postedLeft.map { max($0 - total, 0) }
            case .key(let chord): text = "pressed \(chord.joined(separator: "+"))"
            case .click(_, _, let button, let count):
                let kind = count >= 3 ? "triple click" : count == 2 ? "double click" : "click"
                text = button == .left ? "a \(kind)" : "a \(button.rawValue) \(kind)"
            case .scroll: text = "a scroll"
            case .openApp(let name): text = "opened \(name)"
            case .wait: continue
            }
            if let statuses = entry.statuses, index < statuses.count { text += " (\(statuses[index]))" }
            parts.append(text)
        }
        return parts.joined(separator: "; ") + "."
    }

    private static func tail(_ text: String) -> String {
        text.count > typedTail ? "…" + String(text.suffix(typedTail)) : text
    }

    // Drop settled entries first so uncertain ones keep their protection.
    private mutating func trim() {
        while entries.count > Self.capacity {
            let settled = entries.firstIndex { [.delivered, .noEffect, .reviewed].contains($0.state) && !$0.blocking }
            entries.remove(at: settled ?? 0)
        }
    }
}

private extension EffectLedger.Entry {
    var blocking: Bool { state == .reviewed && (heldBy != nil || needsApproval && !approvalRenewed) }
}

// MARK: Renewal policy

/// What is happening right now. Any true field makes a planned swap wait.
package struct Busy: Equatable, Sendable {
    package var responseOpen: Bool
    package var toolInFlight: Bool
    package var approvalOpen: Bool
    package var inputHeld: Bool
    package var userActive: Bool   // The user is speaking or typing.

    package init(responseOpen: Bool = false, toolInFlight: Bool = false, approvalOpen: Bool = false,
                 inputHeld: Bool = false, userActive: Bool = false) {
        self.responseOpen = responseOpen
        self.toolInFlight = toolInFlight
        self.approvalOpen = approvalOpen
        self.inputHeld = inputHeld
        self.userActive = userActive
    }

    package var idle: Bool { !(responseOpen || toolInFlight || approvalOpen || inputHeld || userActive) }
}

/// Decides when to open the next connection and when to retry after a loss.
@MainActor package final class RenewalPolicy {
    package struct Settings: Sendable {
        package var lead: Duration
        package var margin: Duration
        package var firstDelay: Duration
        package var maxDelay: Duration
        package var maxTries: Int
        package var stableAfter: Duration

        package init(lead: Duration = .seconds(600), margin: Duration = .seconds(30),
                     firstDelay: Duration = .seconds(1), maxDelay: Duration = .seconds(30),
                     maxTries: Int = 6, stableAfter: Duration = .seconds(30)) {
            self.lead = lead
            self.margin = margin
            self.firstDelay = firstDelay
            self.maxDelay = maxDelay
            self.maxTries = maxTries
            self.stableAfter = stableAfter
        }
    }

    package enum Decision: Equatable, Sendable {
        case none
        /// Start building the next connection. Keep using the current one.
        case prepare
        /// Move to the prepared connection now. Nothing is in flight.
        case swap
        /// Expiry is too close to wait. Freeze input, void approvals and
        /// retire queued work, then move to the next connection.
        case force
    }

    package enum Retry: Equatable, Sendable {
        case retry(at: ContinuousClock.Instant)
        /// Stop retrying and show the user that Tandem needs them.
        case needsYou
        /// Stop was pressed. Never reconnect.
        case stopped
    }

    private let clock: any SessionClock
    package let settings: Settings
    package private(set) var expiresAt: ContinuousClock.Instant?
    package private(set) var nextRetry: ContinuousClock.Instant?
    package private(set) var tries = 0
    package private(set) var needsYou = false
    package private(set) var isStopped = false
    private var connectedAt: ContinuousClock.Instant?

    package init(clock: any SessionClock, settings: Settings = Settings()) {
        self.clock = clock
        self.settings = settings
    }

    /// Call when a connection is up. Pass its expiry, or nil if unknown.
    package func connected(expiresAt: ContinuousClock.Instant?) {
        guard !isStopped else { return }
        self.expiresAt = expiresAt
        connectedAt = clock.now
        nextRetry = nil
        needsYou = false
    }

    /// The session on the current connection has started. Keeps whatever expiry that
    /// connection reported, so a later renewal is still scheduled.
    package func up() {
        guard !isStopped else { return }
        if connectedAt == nil { connectedAt = clock.now }
        nextRetry = nil
        needsYou = false
    }

    /// The current connection is being replaced. Its deadline belongs to it alone.
    package func ended() {
        expiresAt = nil
        connectedAt = nil
    }

    /// Call often while connected. `nextReady` is true once the next
    /// connection is built and seeded.
    package func decide(busy: Busy, nextReady: Bool = false) -> Decision {
        guard !isStopped, connectedAt != nil, let expiresAt else { return .none }
        let left = expiresAt - clock.now
        if left <= settings.margin { return .force }
        guard left <= settings.lead else { return .none }
        if !nextReady { return .prepare }
        return busy.idle ? .swap : .none
    }

    /// Call when the connection drops or a reconnect attempt fails.
    package func lost() -> Retry {
        guard !isStopped else { return .stopped }
        if let connectedAt, clock.now - connectedAt >= settings.stableAfter { tries = 0 }
        connectedAt = nil
        expiresAt = nil
        guard tries < settings.maxTries else {
            nextRetry = nil
            needsYou = true
            return .needsYou
        }
        var delay = settings.firstDelay
        for _ in 0..<tries where delay < settings.maxDelay { delay *= 2 }
        delay = min(delay, settings.maxDelay)
        tries += 1
        let at = clock.now + delay
        nextRetry = at
        return .retry(at: at)
    }

    /// Explicit Stop. Every later decision is `.none` and nothing retries.
    package func stopped() {
        isStopped = true
        nextRetry = nil
        expiresAt = nil
        connectedAt = nil
    }
}

// MARK: Seed

/// What the new connection may learn. Text only. There are deliberately no
/// fields for approvals, frame ids, call ids or queued input.
package struct SeedInput: Sendable {
    package let openTasks: String
    package let requests: [String]      // Full text, newest last.
    package let uncertain: String?      // EffectLedger.uncertainNote()
    package let approvalWasOpen: Bool

    package init(openTasks: String, requests: [String], uncertain: String?, approvalWasOpen: Bool) {
        self.openTasks = openTasks
        self.requests = requests
        self.uncertain = uncertain
        self.approvalWasOpen = approvalWasOpen
    }
}

package enum Seed {
    package static let maxMessages = 128
    package static let defaultBudget = 24_000   // Characters, standing in for 8,192 tokens.

    package static let header = "This is a rebuilt conversation. The earlier connection ended. "
        + "Check the screen on a fresh screenshot before any action. Do not assume that anything sent earlier "
        + "reached the Mac or the user. Any earlier approval is void."
    package static let approvalLine = " An action was waiting for approval when the connection ended. "
        + "It was not approved. It needs a new request and a new approval."

    /// Ordered text messages: header, uncertain note, open tasks, then user
    /// requests oldest first. Older requests go first when over budget. The
    /// header, the uncertain note and the newest request are always kept.
    package static func build(_ input: SeedInput, maxMessages: Int = maxMessages,
                              characterBudget: Int = defaultBudget) -> [String] {
        let head = header + (input.approvalWasOpen ? approvalLine : "")
        var fixed = [head]
        if let note = input.uncertain, !note.isEmpty { fixed.append(note) }
        var latest: String?
        if let newest = input.requests.last { latest = "Latest request from the user: " + newest }

        var used = fixed.reduce(0) { $0 + $1.count } + (latest?.count ?? 0)
        var slots = maxMessages - fixed.count - (latest == nil ? 0 : 1)

        var tasks: String?
        if !input.openTasks.isEmpty, slots > 0 {
            let full = "Open tasks before the connection ended: " + input.openTasks
            let room = characterBudget - used
            if full.count <= room { tasks = full }
            else if room > 80 { tasks = String(full.prefix(room - 1)) + "…" }
            if let tasks {
                used += tasks.count
                slots -= 1
            }
        }

        var earlier: [String] = []
        for request in input.requests.dropLast().reversed() {
            guard slots > 0 else { break }
            let message = "Earlier request from the user: " + request
            guard used + message.count <= characterBudget else { break }
            earlier.append(message)
            used += message.count
            slots -= 1
        }
        return fixed + (tasks.map { [$0] } ?? []) + earlier.reversed() + (latest.map { [$0] } ?? [])
    }
}

// MARK: Gap log

/// Periods with no connection. `current` drives a "Reconnecting" label.
@MainActor package final class GapLog {
    package struct Gap: Equatable, Sendable {
        package let start: ContinuousClock.Instant
        package var end: ContinuousClock.Instant?
        package var duration: Duration? { end.map { $0 - start } }
    }

    package static let capacity = 64
    private let clock: any SessionClock
    package private(set) var gaps: [Gap] = []
    package var current: Bool { gaps.last.map { $0.end == nil } ?? false }

    package init(clock: any SessionClock) { self.clock = clock }

    package func lost() {
        guard !current else { return }
        gaps.append(Gap(start: clock.now))
        if gaps.count > Self.capacity { gaps.removeFirst(gaps.count - Self.capacity) }
    }

    package func restored() { close() }
    package func stopped() { close() }

    private func close() {
        guard current else { return }
        gaps[gaps.count - 1].end = clock.now
    }
}

// Decides when the transport counts as lost. Down is lost at once. Wavering, which
// often heals by itself, is lost only after it has lasted the whole grace time.
package struct Liveness: Sendable {
    package var grace: Duration
    private var since: ContinuousClock.Instant?
    package init(grace: Duration = .seconds(15)) { self.grace = grace }
    package mutating func lost(_ link: TransportLink, now: ContinuousClock.Instant) -> Bool {
        switch link {
        case .up: since = nil; return false
        case .down: since = nil; return true
        case .wavering:
            guard let start = since else { since = now; return false }
            guard now - start >= grace else { return false }
            since = nil
            return true
        }
    }
}
