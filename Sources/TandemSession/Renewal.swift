import Foundation
import TandemCore
import TandemInput
import TandemLive

// Pieces that let a session outlive one connection. The service ends a
// connection near `expires_at` and connections can drop. There is no resume:
// a new connection starts from text only and has no visual memory. These
// types decide when to renew and what to tell the new connection. The session
// loop wires them in.

// MARK: Effect ledger

/// The record of what Tandem tried to do to the Mac. An effect whose result
/// never reached the model is uncertain after a connection loss, and the next
/// connection is told so. The record never holds an action back.
package struct EffectLedger: Sendable {
    package static let capacity = 64

    package enum State: Equatable, Sendable {
        case begun        // Dispatched, no result yet.
        case finished     // Result known here. Nothing shows yet that the model received it.
        case delivered    // The model received the result.
        case noEffect     // Nothing was posted.
        case uncertain    // The connection ended before the model saw a result.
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
        var hidden = false            // It typed into a password field. The note leaves the text out.
    }

    package private(set) var entries: [Entry] = []
    package private(set) var epoch = 0

    package init() {}

    // Waiting never posts input.
    private static func needsEntry(_ act: Act) -> Bool {
        act.commands.contains { command in
            guard let command else { return false }
            if case .wait = command { return false }
            return true
        }
    }

    /// Call just before a batch is dispatched.
    package mutating func begin(callID: String, act: Act, task: String?, needsApproval: Bool = false, hidden: Bool = false) {
        guard Self.needsEntry(act) else { return }
        if entries.count >= Self.capacity {
            // Settled work goes first, then the oldest.
            entries.remove(at:entries.firstIndex { [.delivered,.noEffect].contains($0.state) } ?? 0)
        }
        entries.append(Entry(callID: callID, commands: act.commands, task: task, needsApproval: needsApproval,
                             epoch: epoch, state: .begun, hidden: hidden))
    }

    /// The card behind open_app is approved. The same entry goes on, so nothing in it is told twice.
    package mutating func resume(callID: String) {
        guard let index = entries.lastIndex(where:{ $0.callID == callID }) else { return }
        entries[index].statuses = nil
        if entries[index].state != .uncertain { entries[index].state = .begun }
    }
    /// That card was not approved. What stood behind it did not run.
    package mutating func stopped(callID: String) {
        guard let index = entries.lastIndex(where:{ $0.callID == callID }) else { return }
        entries[index].statuses = entries[index].statuses?.map { $0 == "needs_confirmation" ? "skipped" : $0 }
    }

    /// Call when the executor returns. A result that arrives after a loss is
    /// recorded but the entry stays uncertain: the model never saw it.
    package mutating func finish(callID: String, result: BatchResult, hidden: Bool = false) {
        guard let index = entries.lastIndex(where: { $0.callID == callID && $0.statuses == nil }) else { return }
        entries[index].statuses = result.results.map(\.status)
        entries[index].postedCharacters = result.posted_characters
        entries[index].hidden = entries[index].hidden || hidden
        // A posted prefix outweighs an all-skipped command summary.
        let none = (result.posted_characters ?? 0) == 0 && result.results.allSatisfy {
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
        guard let index = entries.lastIndex(where: { $0.callID == callID && $0.epoch == epoch }),
              entries[index].state == .finished else { return }
        entries[index].state = .delivered
    }

    /// The model of connection `seen` acted or answered after its first messages, so it has read what was
    /// uncertain before that connection. Later connections need not be told the result may be missing.
    package mutating func noteReceived(epoch seen: Int) {
        for index in entries.indices where entries[index].state == .uncertain && entries[index].epoch < seen {
            entries[index].state = .delivered
        }
    }

    /// Call when the connection ends for any reason other than Stop.
    package mutating func connectionLost() {
        for index in entries.indices where [.begun, .finished].contains(entries[index].state) {
            entries[index].state = .uncertain
        }
        epoch += 1
    }

    /// What ran, or may have run, with no sign that the model received the result. Facts for the
    /// new connection, whole. Text typed into a password field is left out.
    /// `secure`: a password field has the keyboard now, so an act still running may be typing into it.
    package func uncertainNote(secure: Bool = false) -> String? {
        let open = entries.filter { $0.state == .uncertain }
        guard !open.isEmpty else { return nil }
        var ran = [String](), unknown = [String]()
        func typed(_ entry: Entry) -> [String] { entry.commands.compactMap { if case .type(let text)? = $0 { text } else { nil } } }
        func hides(_ entry: Entry) -> Bool { entry.hidden || (secure && entry.statuses == nil) }
        let secrets = Set(entries.filter(hides).flatMap(typed))
        for var entry in open {
            entry.hidden = hides(entry) || !secrets.isDisjoint(with:typed(entry))
            var line = ""
            if let task = entry.task, !task.isEmpty { line += "Task “\(task)”: " }
            line += Self.describe(entry)
            if entry.needsApproval { line += " It had been approved on a card." }
            if entry.statuses == nil { unknown.append(line) } else { ran.append(line) }
        }
        var text = ""
        for (lead, group) in [
            ("Ran on this Mac before the connection ended; you may not have received the result:", ran),
            ("Started before the connection ended; this Mac has no recorded outcome:", unknown),
        ] where !group.isEmpty {
            let gap = group.count > 1 ? "\n" : " "
            text += (text.isEmpty ? "" : "\n") + lead
            for line in group { text += gap + line }
        }
        return text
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
                    text = "typed \(posted) of \(total) characters"
                    if entry.hidden { text += " into a password field" }
                    else if posted > 0 { text += ": “\(typed.prefix(posted))”" }
                } else {
                    text = "typed \(total) characters" + (entry.hidden ? " into a password field" : ": “\(typed)”")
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

/// What the new connection is told. Text only. There are deliberately no fields for approvals,
/// frame ids, call ids or queued input.
package struct SeedInput: Sendable {
    package let openTasks: String
    package let conversation: [Conversation.Line]   // Everything said and done, oldest first.
    package let uncertain: String?                  // EffectLedger.uncertainNote()
    package let cardWasOpen: Bool
    package let outcome: String                     // What became of the latest request. Empty when nothing did.
    package let state: [String]                     // What holds right now, such as the user's hands on the Mac.

    package init(openTasks: String, conversation: [Conversation.Line], uncertain: String? = nil,
                 cardWasOpen: Bool = false, outcome: String = "", state: [String] = []) {
        self.openTasks = openTasks
        self.conversation = conversation
        self.uncertain = uncertain
        self.cardWasOpen = cardWasOpen
        self.outcome = outcome
        self.state = state
    }
}

package enum Seed {
    /// The service holds 4,194,304 UTF-8 bytes and 128 items for each connection, seed and
    /// screenshots included. A connection is replaced at 3 MiB (BackendHistory.due), so a
    /// fuller seed would be replaced again before it could work.
    package static let byteLimit = 2 * 1024 * 1024

    package static let header = Conversation.mark + " The service connection was replaced. "
        + "Everything from this session follows in order: what the user said, what the assistant answered, "
        + "each action with its result, and each stop or takeover. The latest request from the user is at the end. "
        + "Old screenshots, and the look calls that fetched them, are left out. A fresh screenshot follows."
    package static let cardLine = "A card was open when the connection ended. It closed and its action did not run."
    package static let arrived = "(The latest request from the user arrived here. It is at the end.)"
    static func leftOut(_ count: Int) -> String {
        "The oldest \(count) entries of this session are left out here, because one connection holds a limited amount."
    }

    /// Ordered text parts: header, the conversation oldest first, open tasks, unconfirmed results,
    /// the present state, then the latest request. Only the oldest entries can be left out.
    package static func build(_ input: SeedInput, byteLimit: Int = byteLimit) -> [String] {
        var lines = input.conversation, latest: String?
        if let index = lines.lastIndex(where:\.request) {
            latest = "Latest request from the user: " + lines[index].text
            if index == lines.count - 1 { lines.removeLast() } else { lines[index] = .init(arrived) }
        }
        var after = [String]()
        if !input.openTasks.isEmpty { after.append(input.openTasks) }
        if let note = input.uncertain, !note.isEmpty { after.append(note) }
        if input.cardWasOpen { after.append(cardLine) }
        after += input.state
        if latest != nil, !input.outcome.isEmpty { after.append("About the latest request, which is at the end: " + input.outcome) }
        if let latest { after.append(latest) }

        var room = byteLimit - after.reduce(Conversation.size(header) + 200) { $0 + Conversation.size($1) + 40 }
        var kept = [String]()
        for line in lines.reversed() {
            let text = line.request ? "Earlier request from the user: " + line.text : line.text
            room -= Conversation.size(text) + 40
            guard room >= 0 else { break }
            kept.append(text)
        }
        let missing = lines.count - kept.count
        return [header] + (missing > 0 ? [leftOut(missing)] : []) + kept.reversed() + after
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
