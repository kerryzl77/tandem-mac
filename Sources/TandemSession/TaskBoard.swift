import Foundation
import TandemCore

/// The open goals of one session and when to check them again.
///
/// The model decides which task to create, revise, wait on, finish or cancel
/// through the `tasks` tool. The board keeps the record truthful and owns the
/// wake schedule. Only a turn the user started may create or widen work.
@MainActor package final class TaskBoard {
    package enum Turn: Sendable { case user, hostWake }

    package enum State: String, Sendable {
        case active, waiting, done, cancelled, stopped
        case needsUser = "needs_user"
        var isOpen: Bool { self == .active || self == .waiting || self == .needsUser }
    }

    package enum WatchKind: String, Sendable {
        /// Check when the screen settles after a change.
        case change
        /// Check at a time.
        case timed
        case both
        var onChange: Bool { self != .timed }
        var onTime: Bool { self != .change }
    }

    package struct Watch: Equatable, Sendable {
        package var condition: String
        package var kind: WatchKind
        package var deadline: ContinuousClock.Instant?
        /// The interval the model asked for. Timed checks start here.
        package var checkInterval: Duration?
        /// The current interval. It doubles while the screen stays still.
        package var interval: Duration?
        package var nextCheck: ContinuousClock.Instant?
        package var checks = 0
        package var lastCheck: ContinuousClock.Instant?
        /// Change checks stop after repeated wakes with no progress.
        package var paused = false
        /// The screen changed while this watch was waiting, and no check has looked since.
        var changedSinceCheck = false
        var idleWakes = 0
        var changeGap: Duration
        var lastChangeWake: ContinuousClock.Instant?
    }

    package struct Item: Equatable, Sendable {
        package let id: String
        package var goal: String
        package var revision = 1
        package var state = State.active
        package var watch: Watch?
        package var progress: String?
        // Preserve one note about earlier effects without presenting it as
        // the status of a different goal or condition.
        var earlierProgress: String?
        mutating func retireProgress() {
            guard let progress else { return }
            earlierProgress = progress
            self.progress = nil
        }
        // What a watch waited for and its time limit, before the user changed the goal. It wakes nothing. It is told
        // and remembered until a new wait takes its place, and that wait keeps the limit unless the user changes it.
        package var earlierWatch: Watch?
        package var result: String?
        package let created: ContinuousClock.Instant
        package var updated: ContinuousClock.Instant
        /// The request number that created or last revised the task.
        package var request: Int
        /// The request number that created it.
        package let born: Int
        var sendTo: String?
        // A watch that ran out is told by its result, until the goal is changed.
        package var shownEarlierWatch: Watch? { state == .active ? earlierWatch : nil }

        mutating func setScope(_ args:[String:Any]) {
            // The destination as the model gave it, kept with the goal so later turns can read it.
            sendTo = (args["send_to"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    package private(set) var items = [Item]()
    /// The calendar time now, for a limit that is given as a date.
    package var date: () -> Date = { Date() }
    package var open: [Item] { items.filter { $0.state.isOpen } }

    private let clock: any SessionClock
    private let minimumWakeGap: Duration
    private let backoffCap: Duration
    private let idleWakeLimit: Int
    private var counter = 0
    private var lastChangeWake: ContinuousClock.Instant?
    private var waking: Set<String>?
    private var progressedInWake = Set<String>()
    private var answeredInWake = Set<String>()
    private var checking = [(id: String, revision: Int)]()
    private var expiredInCheck = false
    /// Goals with a declined or expired review and the turn it happened in. The mark stays with the goal through revisions, other tasks, new words and
    /// new connections. It goes when the goal is cancelled, or finished after a later request
    /// in which an action for this same goal cleared its review and
    /// all of that action ran. A Yes for another goal, or a partly run action, releases nothing.
    private var declined = [String: (turn: Int, expired: Bool)]()
    /// Completion evidence only. Never consulted by the executor as authority for another action.
    /// Invalidated by a new decline or a change of goal, independent of intervening questions.
    private var executions = [String: Int]()
    // The user agreed but the desktop target changed before execution.
    // Keep this separate from a refusal or an action missing a task ID.
    private var invalidated = [String:String]()
    package func invalidateReview(_ goal: String, reason: String) {
        guard items.contains(where:{ $0.id == goal && $0.state.isOpen }) else { return }
        invalidated[goal] = reason
        executions[goal] = nil
    }
    /// The tasks of the check that is running.
    package var checked: [String] { checking.map(\.id) }

    /// Expiry and an explicit No block the same effects. Keep the reason with its goal.
    package func decline(_ id: String?, turn: Int, expired: Bool = false) {
        guard let id, items.contains(where: { $0.id == id && $0.state.isOpen }) else { return }
        invalidated[id] = nil
        declined[id] = (turn, expired)
        executions[id] = nil
    }
    /// Every command of an action the user approved for this goal ran during this request.
    /// revision: the goal's revision when the user said Yes. A goal revised since is another goal.
    package func approved(_ id: String, turn: Int, revision: Int) {
        guard items.contains(where: { $0.id == id && $0.state.isOpen && $0.revision == revision }) else { return }
        invalidated[id] = nil
        executions[id] = turn
    }
    /// What this Mac did about a goal's actions, in order: Tandem's own record. The model writes
    /// notes and results and cannot write this.
    private var records = [String:[String]]()
    package func record(_ id: String, _ text: String) {
        guard items.contains(where:{ $0.id == id }) else { return }
        records[id,default:[]].append(text)
    }
    package func record(of id: String) -> String? {
        records[id].map { "Tandem's record: " + $0.joined(separator:" ") }
    }
    // The last card of a goal whose action did not run in full, and what ran after it. One that named no
    // goal counts for the goals there were in its request, if they close before an approved action runs.
    // A record: nothing here refuses.
    package struct Stopped {
        // cutOff: the action began and ended early, so nobody knows what it did.
        package enum End { case stopped, expired, notRun, cutOff }
        var end: End, unnamed = false
        var request = 0         // The request its card was opened in.
        var since = 0           // How many approved actions were on record when the card ended.
        var ran = 0             // Approved actions of this goal since then, as the goal reads now.
        var before = 0          // The same, before the goal was changed.
        var after = 0, other = false    // Approved actions that ran and leave the claim as it is.
        package init(_ end: End, unnamed: Bool = false, request: Int = 0, since: Int = 0) {
            self.end = end; self.unnamed = unnamed; self.request = request; self.since = since
        }
        package func fact(_ earlier: Earlier = Earlier()) -> String {
            let later = other ? "an approved action for another task" : "an approved action"
            if before > 0 { return "an approved action ran before the goal was changed, " + (after == 0 ? "none" : later) + " ran after." }
            let what = switch end {
            case .stopped: "was stopped, "
            case .expired: "expired, "
            case .notRun: "was approved and its action did not run, "
            case .cutOff: "was approved, its action was cut off and the outcome is unknown, "
            }
            let first = [(earlier.old," ran before the goal was changed"),(earlier.own," ran"),(earlier.unnamed," that named no task ran")]
                .filter { $0.0 > 0 }.map { ($0.0 == 1 ? "an approved action" : "\($0.0) approved actions") + $0.1 }
            return (first.isEmpty ? "" : first.joined(separator:", ") + ", then ") + (unnamed ? "a card that named no task " : "the card ") + what
                + (after == 0 ? "no approved action" : later) + " ran afterwards."
        }
        func fields(_ earlier: Earlier) -> [String:Any] {
            var out: [String:Any] = ["approved_actions_after":after]
            if earlier.own > 0 { out["approved_actions_before_card"] = earlier.own }
            if earlier.unnamed > 0 { out["approved_actions_without_task_before_card"] = earlier.unnamed }
            if earlier.old + before > 0 { out["approved_actions_before_revision"] = earlier.old + before }
            if before == 0 {
                switch end {
                case .stopped: out["card"] = "stopped"
                case .expired: out["card"] = "expired"
                case .notRun: out["card"] = "approved"; out["outcome"] = "did not run"
                case .cutOff: out["card"] = "approved"; out["outcome"] = "unknown"
                }
            }
            if after > 0, other { out["for_another_task"] = true }
            return out
        }
    }
    private var stopped = [String:Stopped](), stoppedUnnamed: Stopped?
    // Every approved action whose press ran, once, with the goal its card named and that goal's revision.
    private var runs = [(goal: String?, revision: Int, request: Int)]()
    // What ran before a card: for the goal as it reads now, for the goal before it was changed, and in the
    // card's request for no named goal. Work for another goal is not in it.
    package struct Earlier { package var own = 0, old = 0, unnamed = 0; package init(own: Int = 0) { self.own = own } }
    private func ran(_ id: String, before card: Stopped? = nil) -> Earlier {
        var out = Earlier()
        for run in runs.prefix(card?.since ?? runs.count) {
            if run.goal == id { if run.revision < changed[id] ?? 0 { out.old += 1 } else { out.own += 1 } }
            else if run.goal == nil, let card, run.request == card.request { out.unnamed += 1 }
        }
        return out
    }
    private var changed = [String:Int]()        // The revision in which the words of a goal last changed.
    package func cardStopped(_ id: String?, _ end: Stopped.End, request: Int) {
        let card = Stopped(end,unnamed:id == nil,request:request,since:runs.count)
        if let id { stopped[id] = card } else { stoppedUnnamed = card }
    }
    // A goal made in a later request has nothing to do with that card.
    private func unnamedCard(for id: String) -> Stopped? {
        guard let card = stoppedUnnamed, let item = items.first(where:{ $0.id == id }), item.born <= card.request else { return nil }
        return card
    }
    // Open goals with a progress note since then. The card is shown beside the note until an approved action runs, and
    // it is not kept: the note changes nothing about how the goal ends.
    private var noted = Set<String>()
    private func shownCard(_ id: String) -> Stopped? {
        if let card = stopped[id], card.ran == 0 { return card }
        return noted.contains(id) ? unnamedCard(for:id) : nil
    }
    /// An approved run that named no task answers the claim of the only goal being worked on. With
    /// several it stays without one.
    package var onlyGoal: String? { open.count == 1 && open[0].state != .waiting ? open[0].id : nil }
    /// The press of an approved action ran. `revision`: the goal's revision on the card.
    /// Returns the closed goals whose record this changes.
    package func approvedRan(_ id: String?, revision: Int? = nil, request: Int = 0) -> [String] {
        runs.append((id,revision ?? items.first { $0.id == id }?.revision ?? 0,request))
        if let id {
            if stopped[id] == nil { stopped[id] = unnamedCard(for:id) }
        }
        stoppedUnnamed = nil
        noted = []
        let open = open.map(\.id), own = id ?? onlyGoal
        var closed = [String]()
        for goal in items.map(\.id) {
            guard var card = stopped[goal], card.ran == 0 else { continue }
            if goal == own, open.contains(goal) {
                if let revision, let changed = changed[goal], changed > revision { card.before += 1 } else { card.ran += 1 }
            } else {
                card.after += 1
                card.other = id != nil && id != goal
                closed.append(goal)
            }
            stopped[goal] = card
        }
        return closed.filter { !open.contains($0) }
    }
    /// The fact beside a claim, when no approved action of this goal, as it reads now, ran after its card closed.
    package func unconfirmed(_ id: String) -> String? { shownCard(id).map { $0.fact(ran(id,before:$0)) } }
    package func isDeclined(_ id: String) -> Bool {
        guard let since = declined[id]?.turn else { return false }
        return (executions[id] ?? since) <= since
    }

    // A new No clears `executions`, so an action recorded beside one always ran after it.
    private func declinedFact(_ id: String) -> String? {
        guard isDeclined(id) else { return nil }
        return (declined[id]?.expired == true ? "An approval request expired" : "The user declined an action") + " for this goal. It did not run."
            + (executions[id] == nil ? "" : " A later approved action ran.")
    }
    private func approvedFact(_ id: String) -> String? {
        guard executions[id] != nil else { return nil }
        return "An approved action ran on this Mac." + (isDeclined(id) ? " It came after the card that did not run." : "")
    }

    package init(clock: any SessionClock, minimumWakeGap: Duration = .seconds(5),
                 backoffCap: Duration = .seconds(600), idleWakeLimit: Int = 3) {
        self.clock = clock
        self.minimumWakeGap = minimumWakeGap
        self.backoffCap = backoffCap
        self.idleWakeLimit = idleWakeLimit
    }

    // MARK: Tool

    package static let tool: [String: Any] = [
        "type": "function", "name": "tasks", "strict": false,
        "description": "The list of separate goals. create(goal) and revise(id, goal) run in a turn the user started. revise replaces the goal and drops its watch. wait(id, condition) keeps a task open and starts a watch. progress(id, note) replaces its progress. done(id, result) closes a task with its outcome. cancel(id) closes one that is no longer wanted. list returns open tasks. Each response has status (ok or failed), count and open. task.state is the state of the goal. Success except list returns task. Failure returns reason.",
        "parameters": [
            "type": "object", "required": ["op"], "additionalProperties": false,
            "properties": [
                "op": ["type": "string", "enum": ["create", "revise", "wait", "progress", "done", "cancel", "list"]] as [String: Any],
                "id": ["type": "string", "description": "Task id from an earlier result, such as t1. Needed for every op except create and list."] as [String: Any],
                "send_to": ["type":"string","description":"On create or revise: the destination, in the user’s words, of a send after a wait or of ongoing updates. Absent for observation alone."] as [String:Any],
                "goal": ["type": "string", "description": "For create and revise: the user's whole goal in full."] as [String: Any],
                "condition": ["type": "string", "description": "For wait: the observable change that wakes this task."] as [String: Any],
                "kind": ["type": "string", "enum": ["change", "timed", "both"],
                         "description": "For wait: change checks after settled screen changes only. timed and both require check_seconds. both also checks changes. Default change, or both with check_seconds."] as [String: Any],
                "check_seconds": ["type": "number", "minimum": 1, "maximum": 2592000, "description": "For wait: initial timed interval. Unused with change. Checks back off while still. watch.next_check_in_seconds has the schedule."] as [String: Any],
                "deadline_seconds": ["type": ["number", "null"], "minimum": 1, "maximum": 2592000, "description": "For wait: a new time limit the user set, counted from now, or null to remove the limit. Expiry leaves the task open as needs_user. Repeating the same watch preserves its deadline unless the user changes it. App checks cannot extend it."] as [String: Any],
                "deadline": ["type": "string", "description": "For wait: a time limit that recall returned as deadline or earlier_deadline, passed back unchanged to keep that limit."] as [String: Any],
                "note": ["type": "string", "description": "For progress: what is done and what remains."] as [String: Any],
                "result": ["type": "string", "description": "For done: the outcome."] as [String: Any],
            ] as [String: Any],
        ] as [String: Any],
    ]

    /// Runs one `tasks` call given as JSON text.
    package func handle(json: String, turn: Turn, request: Int, unseen: Bool = false) -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let arguments = object as? [String: Any]
        else { return failure("The arguments are not one JSON object with an op field.") }
        return handle(arguments, turn: turn, request: request, unseen: unseen)
    }

    /// Runs one `tasks` call. A failed call changes nothing. unseen: the screen has changed
    /// since the model's last screenshot. A new watch does not count that change, so it is told.
    package func handle(_ arguments: [String: Any], turn: Turn, request: Int, unseen: Bool = false) -> [String: Any] {
        apply(arguments,turn:turn,request:request,unseen:unseen)
    }

    private func apply(_ arguments:[String:Any], turn:Turn, request:Int, unseen:Bool) -> [String:Any] {
        guard let op = arguments["op"] as? String else { return failure("op is missing.") }
        let now = clock.now
        switch op {
        case "list": return success(nil)
        case "create":
            guard turn == .user else { return failure("Only a user turn can create a task. No user spoke in this turn.") }
            guard let goal = text(arguments["goal"]) else { return failure("create needs a non-empty goal.") }
            counter += 1
            items.append(Item(id: "t\(counter)", goal: goal, created: now, updated: now, request: request, born: request))
            items[items.count-1].setScope(arguments)
            return success(items.count - 1)
        default:
            break
        }
        guard ["revise", "wait", "progress", "done", "cancel"].contains(op) else {
            return failure("Unknown op \(op). The ops are create, revise, wait, progress, done, cancel and list.")
        }
        guard let id = arguments["id"] as? String else { return failure("\(op) needs an id.") }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return failure("There is no task \(id).") }
        let state = items[index].state
        guard state.isOpen else { return failure("Task \(id) is already \(state.rawValue).") }
        var item = items[index], unseenByWatch = false, limitFact: String?
        switch op {
        case "revise":
            guard turn == .user else { return failure("Only a user turn can revise a task. No user spoke in this turn.") }
            guard let goal = text(arguments["goal"]) else { return failure("revise needs a non-empty goal.") }
            item.retireProgress()
            if goal != item.goal {
                // What ran so far ran for the goal as it read then.
                changed[id] = item.revision + 1
                if let card = stopped[id], card.ran > 0 { stopped[id]?.before += card.ran; stopped[id]?.ran = 0 }
            }
            item.goal = goal
            item.revision += 1
            item.request = request
            item.setScope(arguments)
            // A Yes was for the goal as it read then. The revised goal needs its own.
            executions[id] = nil
            // The old condition belonged to the old goal. It must not wake anything now.
            // The model sets a new wait if the new goal needs one, and is told what the old one was.
            item.earlierWatch = item.watch ?? item.earlierWatch
            item.watch = nil
            item.state = .active
        case "wait":
            guard let condition = text(arguments["condition"]) else { return failure("wait needs a non-empty condition.") }
            var check: Duration?, deadline: Duration?, lifted = false
            if let raw = arguments["check_seconds"] {
                guard let seconds = number(raw), seconds >= 1 else { return failure("check_seconds accepts a number from 1 to 2592000.") }
                check = .seconds(seconds)
            }
            if arguments["deadline_seconds"] is NSNull { lifted = true }
            else if let raw = arguments["deadline_seconds"] {
                guard let seconds = number(raw), seconds >= 1 else { return failure("deadline_seconds accepts a number from 1 to 2592000.") }
                deadline = .seconds(seconds)
            }
            // A limit that recall returned is a date. It becomes a moment of this session once, here.
            var moment: ContinuousClock.Instant?
            if let raw = arguments["deadline"] {
                guard arguments["deadline_seconds"] == nil else { return failure("wait takes deadline or deadline_seconds, one of the two.") }
                guard let text = raw as? String, let time = ISO8601DateFormatter().date(from: text) else {
                    return failure("deadline accepts the date and time that recall returned, such as 2026-12-31T16:00:00Z.")
                }
                moment = now + .seconds(time.timeIntervalSince(date()))
            }
            var kind: WatchKind = check == nil ? .change : .both
            if let raw = arguments["kind"] {
                guard let name = raw as? String, let parsed = WatchKind(rawValue: name) else {
                    return failure("kind is change, timed or both.")
                }
                kind = parsed
            }
            if kind.onTime && check == nil { return failure("A \(kind.rawValue) watch needs check_seconds.") }
            if !kind.onTime { check = nil }
            // A limit set in a user turn is an absolute time. It holds through a changed goal and a reworded watch, until
            // a user turn sets another one or removes it. A turn the app started can do neither.
            let limit = (item.watch ?? item.earlierWatch)?.deadline
            let given = turn == .user ? moment ?? deadline.map { now + $0 } : nil
            let kept = turn == .hostWake || given == nil && !lifted ? limit : nil
            if let until = kept ?? given, until <= now {
                return failure("The time limit set earlier has passed, so no watch started. In a turn the user started, a number in deadline_seconds sets a new one and null removes it.")
            }
            answeredInWake.insert(id)
            let same = item.watch.map { state == .waiting && $0.condition == condition && $0.kind == kind && $0.checkInterval == check } ?? false
            // A check that sets the same watch again already knows its limit.
            if let kept, turn == .user || !same || arguments["deadline_seconds"] != nil || moment != nil {
                limitFact = "The time limit set earlier still holds, with \(Int(seconds(kept - now))) seconds left. In a turn the user started, a number in deadline_seconds replaces it and null removes it."
            }
            if turn == .user, lifted, limit != nil { limitFact = "The time limit set earlier was removed." }
            if same, given == nil || limit != nil {
                // The same watch again keeps its schedule. A turn the app started also keeps
                // the deadline, so re-arming on every wake cannot push it out. When the user
                // asks for a new limit, it counts from now.
                if turn == .user, given != nil || lifted { item.watch?.deadline = given }
                break
            }
            // Where no limit was set, a turn the app started cannot invent one.
            var next = Watch(condition: condition, kind: kind, deadline: kept ?? given,
                               checkInterval: check, interval: check, nextCheck: check.map { now + $0 },
                               changeGap: minimumWakeGap)
            if turn == .hostWake, let old = item.watch {
                // Rephrasing the same watch cannot clear its idle checks or backoff.
                next.idleWakes = old.idleWakes
                next.changeGap = old.changeGap
                next.lastChangeWake = old.lastChangeWake
                next.paused = old.paused
            } else {
                markProgress(id)
            }
            if let old = item.watch, old.condition != condition { item.retireProgress() }
            item.earlierWatch = nil
            item.watch = next
            item.state = .waiting
            unseenByWatch = unseen
        case "progress":
            guard let note = text(arguments["note"]) else { return failure("progress needs a non-empty note.") }
            item.earlierProgress = nil
            item.progress = note
            if unnamedCard(for:id) != nil { noted.insert(id) }
            markProgress(id)
        case "done":
            guard let result = text(arguments["result"]) else { return failure("done needs a non-empty result.") }
            item.result = result
            item.state = .done
            item.earlierWatch = nil
            if stopped[id] == nil || stopped[id]?.ran != 0, let card = unnamedCard(for:id) { stopped[id] = card }
            noted.remove(id)
            item.watch = nil
            markProgress(id)
        default:
            declined[id] = nil
            executions[id] = nil
            invalidated[id] = nil
            noted.remove(id)
            item.state = .cancelled
            item.earlierWatch = nil
            item.watch = nil
            markProgress(id)
        }
        if state == .needsUser && (op == "revise" || op == "wait") { item.result = nil }
        item.updated = now
        items[index] = item
        var out = success(index)
        out["time_limit"] = limitFact
        if unseenByWatch {
            out["screen_changed"] = "The screen changed after your last screenshot."
        }
        return out
    }

    // MARK: Wakes

    /// The screen settled after a change. Only the watches waiting now are owed a check for it.
    /// The mark lives in the watch, so it goes when the watch ends or is replaced.
    package func noteChange() {
        for index in items.indices where items[index].state == .waiting { items[index].watch?.changedSinceCheck = true }
    }

    /// Call when the screen settles after a change. Returns the waiting tasks to
    /// check now. A change inside the minimum gap is kept and returned by `due`.
    package func screenSettled(now: ContinuousClock.Instant) -> [Item] {
        noteChange()
        return owed(now: now)
    }

    /// The checks owed for changes noted earlier, for example while the user had the Mac.
    package func owed(now: ContinuousClock.Instant) -> [Item] {
        for index in items.indices where items[index].state == .waiting && items[index].watch?.changedSinceCheck == true {
            if let base = items[index].watch!.checkInterval {
                items[index].watch!.interval = base
                let soon = now + base
                if let next = items[index].watch!.nextCheck, next < soon {} else { items[index].watch!.nextCheck = soon }
            }
            // A change the app did not cause resumes paused change checks.
            if waking == nil { items[index].watch!.paused = false }
        }
        return changeWakes(now: now)
    }

    /// Timed checks whose time has come, plus a change kept back by the gap.
    /// Each returned task is rescheduled.
    package func due(now: ContinuousClock.Instant) -> [Item] {
        var ready = Set<String>()
        for index in items.indices {
            guard items[index].state == .waiting, var watch = items[index].watch, watch.kind.onTime,
                  let next = watch.nextCheck, next <= now, !expired(watch, now) else { continue }
            let base = watch.checkInterval!
            let current = watch.interval ?? base
            watch.interval = watch.changedSinceCheck ? base : min(current * 2, max(backoffCap, base))
            watch.nextCheck = now + watch.interval!
            checked(&watch, now)
            items[index].watch = watch
            ready.insert(items[index].id)
        }
        let changed = Set(changeWakes(now: now).map(\.id))
        return items.filter { ready.contains($0.id) || changed.contains($0.id) }
    }

    /// Moves waiting tasks past their deadline to needs_user and returns them.
    package func expire(now: ContinuousClock.Instant) -> [Item] {
        var ended = [Item]()
        for index in items.indices {
            guard items[index].state == .waiting, let watch = items[index].watch, expired(watch, now) else { continue }
            if waking?.contains(items[index].id) == true { expiredInCheck = true }
            items[index].state = .needsUser
            items[index].result = "The watch ran out at its deadline before this was seen: \(watch.condition)"
            items[index].earlierWatch = watch
            items[index].watch = nil
            items[index].updated = now
            ended.append(items[index])
        }
        return ended
    }

    /// The earliest time the host should call `expire` and `due` again.
    package func nextWake(now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        var times = [ContinuousClock.Instant]()
        for item in items where item.state == .waiting {
            guard let watch = item.watch else { continue }
            if let deadline = watch.deadline { times.append(deadline) }
            if watch.kind.onTime, let next = watch.nextCheck { times.append(next) }
            if watch.changedSinceCheck, waking == nil, watch.kind.onChange, !watch.paused {
                var earliest = lastChangeWake.map { $0 + minimumWakeGap } ?? now
                if let own = watch.lastChangeWake { earliest = max(earliest, own + watch.changeGap) }
                times.append(earliest)
            }
        }
        return times.min()
    }

    /// The host started a model turn to check these tasks.
    package func wakeStarted(_ ids: [String]) {
        waking = Set(ids)
        progressedInWake = []
        answeredInWake = []
        checking = items.filter { ids.contains($0.id) }.map { ($0.id,$0.revision) }
        expiredInCheck = false
    }

    /// The wake turn ended. Three wakes in a row with no progress pause change
    /// checks for that task until the screen changes or the user speaks.
    /// cutOff: something ended the turn before the model was done, so a check is still owed.
    package func wakeEnded(progressed: Bool, cutOff: Bool = false, preempted: Bool = false) {
        guard let ids = waking else { return }
        waking = nil
        for index in items.indices where ids.contains(items[index].id) && items[index].watch != nil {
            if expiredInCheck {
                let item = items[index]
                guard checking.contains(where: { $0.id == item.id && $0.revision == item.revision }) else { continue }
                if item.watch?.kind == .timed { items[index].watch?.nextCheck = clock.now }
                else { items[index].watch?.changedSinceCheck = true }
                continue
            }
            if cutOff, !answeredInWake.contains(items[index].id) {
                items[index].watch!.changedSinceCheck = true
                // A user took the turn before the check went out. Timers ignore
                // change notifications and due() already advanced this one.
                if preempted, items[index].watch!.kind == .timed {
                    items[index].watch!.nextCheck = clock.now
                    continue
                }
            }
            if progressed || progressedInWake.contains(items[index].id) {
                items[index].watch!.idleWakes = 0
                items[index].watch!.changeGap = minimumWakeGap
                continue
            }
            items[index].watch!.idleWakes += 1
            if items[index].watch!.idleWakes >= idleWakeLimit {
                items[index].watch!.paused = true
                items[index].watch!.idleWakes = 0
                items[index].watch!.changeGap = min(items[index].watch!.changeGap * 2, max(backoffCap, minimumWakeGap))
            }
        }
        progressedInWake = []
    }

    /// Call at the start of every user turn (speech or typing). Paused change checks resume.
    package func userSpoke() {
        for index in items.indices where items[index].watch != nil {
            items[index].watch!.paused = false
            items[index].watch!.idleWakes = 0
            items[index].watch!.changeGap = minimumWakeGap
        }
    }

    /// The text sent with the fresh screenshot on a wake.
    package func wakeNote(for checks: [Item]) -> String {
        var lines = ["The app started this turn and no user spoke. It is checking these open tasks against the attached fresh screenshot:"]
        for item in checks {
            lines.append("- \(item.id) (revision \(item.revision)): \(item.goal)")
            if let watch = item.watch { lines.append("  Condition: \(watch.condition)") }
            if let prior = item.earlierProgress { lines.append("  Earlier note: \(prior)") }
            if let progress = item.progress { lines.append("  Progress so far: \(progress)") }
            lines += facts(item.id).map { "  " + $0 }
        }
        lines.append("Only a turn the user started can create or revise tasks.")
        return lines.joined(separator: "\n")
    }

    // MARK: Records

    /// The open tasks, sent with every tool result.
    package func summary() -> [String: Any] {
        let now = clock.now
        let list = open.map { describe($0, now) }
        return ["open": list, "count": list.count]
    }

    // What became of a goal, for every text that repeats it.
    private func facts(_ id: String) -> [String] {
        var facts = [declinedFact(id),approvedFact(id)].compactMap { $0 }
        if let reason = invalidated[id] { facts.append(reason) }
        if let record = record(of:id) { facts.append(record) }
        else if let fact = unconfirmed(id) { facts.append("Tandem's record: " + fact) }
        return facts
    }

    /// A bounded plain-text record of open tasks for rebuilding a conversation.
    package func seed(limitCharacters limit: Int) -> String {
        let header = "Open tasks from earlier in this session."
        let marker = "\n(shortened: some text was left out)"
        let tasks = open
        func render(_ cap: Int?) -> String {
            var lines = [header]
            for item in tasks {
                var goal = item.goal
                if let cap, goal.count > cap { goal = String(goal.prefix(max(cap - 1, 0))) + "…" }
                var line = "- \(item.id), revision \(item.revision), \(item.state.rawValue): \(goal)"
                if let watch = item.watch { line += "\n  Watching for: \(watch.condition) (\(watch.kind.rawValue))" }
                if let prior = item.shownEarlierWatch {
                    line += "\n  Watched for before the task was changed: \(prior.condition)"
                    if let deadline = prior.deadline { line += " (time limit: \(Int(max(0,seconds(deadline - clock.now)))) seconds left)" }
                }
                if let prior = item.earlierProgress { line += "\n  Earlier note, written by the assistant: \(prior)" }
                if let progress = item.progress { line += "\n  Note, written by the assistant: \(progress)" }
                for fact in facts(item.id) { line += "\n  " + fact }
                lines.append(line)
            }
            if tasks.isEmpty { lines.append("None.") }
            return lines.joined(separator: "\n")
        }
        let full = render(nil)
        if full.count <= limit { return full }
        let fixed = render(0).count
        let share = (limit - marker.count - fixed) / max(tasks.count, 1)
        var text = share > 0 ? render(share) : full
        if text.count + marker.count > limit { text = String(text.prefix(max(limit - marker.count, 0))) }
        return String((text + marker).prefix(limit))
    }

    /// Stop: every open task ends as stopped. Returns them so the app can save them as unfinished.
    package func endAll(reason: String) -> [Item] {
        let now = clock.now
        var ended = [Item]()
        for index in items.indices where items[index].state.isOpen {
            items[index].state = .stopped
            items[index].result = reason
            items[index].watch = nil
            items[index].updated = now
            ended.append(items[index])
        }
        waking = nil
        return ended
    }

    // MARK: Private

    private func changeWakes(now: ContinuousClock.Instant) -> [Item] {
        guard waking == nil else { return [] }
        if let last = lastChangeWake, now - last < minimumWakeGap { return [] }
        var woken = [Item]()
        for index in items.indices {
            guard items[index].state == .waiting, var watch = items[index].watch, watch.kind.onChange,
                  watch.changedSinceCheck, !watch.paused, !expired(watch, now) else { continue }
            if let own = watch.lastChangeWake, now - own < watch.changeGap { continue }
            watch.lastChangeWake = now
            checked(&watch, now)
            items[index].watch = watch
            woken.append(items[index])
        }
        if !woken.isEmpty { lastChangeWake = now }
        return woken
    }

    private func checked(_ watch: inout Watch, _ now: ContinuousClock.Instant) {
        watch.checks += 1
        watch.lastCheck = now
        watch.changedSinceCheck = false
    }

    private func expired(_ watch: Watch, _ now: ContinuousClock.Instant) -> Bool {
        watch.deadline.map { now >= $0 } ?? false
    }

    private func markProgress(_ id: String) {
        if waking?.contains(id) == true { progressedInWake.insert(id) }
    }

    private func describe(_ item: Item, _ now: ContinuousClock.Instant) -> [String: Any] {
        var out: [String: Any] = ["id": item.id, "goal": item.goal, "revision": item.revision,
                                  "state": item.state.rawValue, "request": item.request]
        if let name = item.sendTo { out["send_to"] = name }
        if let prior = item.earlierProgress { out["earlier_progress"] = prior }
        if let prior = item.shownEarlierWatch { out["earlier_watch"] = describe(earlier:prior,now) }
        if let progress = item.progress { out["progress"] = progress }
        if let result = item.result { out["result"] = result }
        if item.progress != nil || item.earlierProgress != nil || item.result != nil { out["written_by"] = "assistant" }
        let ran = ran(item.id)
        if let card = shownCard(item.id) { out["tandem_record"] = card.fields(self.ran(item.id,before:card)) }
        else if ran.own + ran.old > 0 {
            out["tandem_record"] = ["approved_actions_run":ran.own].merging(ran.old > 0 ? ["approved_actions_before_revision":ran.old] : [:]) { $1 }
        }
        if let fact = approvedFact(item.id) { out["reviewed_action"] = fact }
        if let fact = declinedFact(item.id) { out["declined"] = fact }
        if let reason = invalidated[item.id] { out["held"] = reason }
        if let watch = item.watch {
            var w: [String: Any] = ["condition": watch.condition, "kind": watch.kind.rawValue,
                                    "checks": watch.checks, "paused": watch.paused]
            if let base = watch.checkInterval { w["check_seconds"] = seconds(base) }
            if let next = watch.nextCheck, watch.kind.onTime { w["next_check_in_seconds"] = max(0, seconds(next - now)) }
            if let deadline = watch.deadline { w["deadline_in_seconds"] = max(0, seconds(deadline - now)) }
            if watch.paused {
                w["note"] = "Change checks are paused after \(idleWakeLimit) checks in a row with no progress. They resume when the screen changes or the user speaks."
            }
            out["watch"] = w
        }
        return out
    }

    private func describe(earlier watch: Watch, _ now: ContinuousClock.Instant) -> [String: Any] {
        var out: [String: Any] = ["condition": watch.condition]
        if let deadline = watch.deadline { out["deadline_in_seconds"] = max(0, seconds(deadline - now)) }
        return out
    }

    private func success(_ index: Int?) -> [String: Any] {
        var out = summary()
        out["status"] = "ok"
        if let index { out["task"] = describe(items[index], clock.now) }
        return out
    }

    private func failure(_ reason: String) -> [String: Any] {
        var out = summary()
        out["status"] = "failed"
        out["reason"] = reason + " Nothing changed."
        return out
    }

    private func text(_ value: Any?) -> String? {
        guard let string = value as? String, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return string
    }

    private func number(_ value: Any) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite && double <= 30 * 86_400 ? double : nil
    }

    private func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return (Double(parts.seconds) + Double(parts.attoseconds) / 1e18).rounded(toPlaces: 1)
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let scale = pow(10, Double(places))
        return (self * scale).rounded() / scale
    }
}
