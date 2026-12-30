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
        package var result: String?
        package let created: ContinuousClock.Instant
        package var updated: ContinuousClock.Instant
        /// The request number that created or last revised the task.
        package var request: Int
        var showUpdates = false
        var codexThrough: Int?

        mutating func setScope(_ args:[String:Any], words:String) {
            showUpdates = args["show_updates"] as? Bool == true
            codexThrough = args["codex_updates"] as? Bool == true && RoutineSend.mentions("Codex",in:words) ? request : nil
        }
    }

    // A status turn can leave an earlier watch intact. The turn itself
    // cannot submit an update under that standing instruction.
    func retainedUpdates(in request:Int) -> Bool {
        open.contains { $0.request < request && $0.codexThrough == request }
    }
    package private(set) var items = [Item]()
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
    package var checkingSeveral: Bool { checking.count > 1 }
    private var expiredInCheck = false
    /// Goals with an action the user declined at review, and the user turn it happened in. The mark stays with the goal through revisions, other tasks, new words and
    /// new connections. It goes when the goal is cancelled, or finished after a later request
    /// in which an action for this same goal cleared its review and
    /// all of that action ran. A Yes for another goal, or a partly run action, releases nothing.
    private var declined = [String: Int]()
    /// Completion evidence only. Never consulted by the executor as authority for another action.
    /// Invalidated by a new decline or a change of goal, independent of intervening questions.
    private var executions = [String: Int]()
    /// Goals a risky action was held back for because it named none of them. It was never
    /// shown to the user and did not run. The hold outlives other turns, other tasks' approvals
    /// and new connections. It ends when one of these goals is named and its action reviewed:
    /// the others are freed at the review, and the named one after a No (which marks it
    /// declined) or once all of the approved action ran. Cancelling a goal frees it too.
    // The user agreed but the desktop target changed before execution.
    // Keep this separate from a refusal or an action missing a task ID.
    private var invalidated = [String:String]()
    package func invalidateReview(_ goal: String, reason: String) {
        guard items.contains(where:{ $0.id == goal && $0.state.isOpen }) else { return }
        invalidated[goal] = reason
        executions[goal] = nil
    }
    private var withheld = Set<String>()
    package func withhold(_ ids: [String]) {
        withheld.formUnion(ids.filter { id in items.contains { $0.id == id && $0.state.isOpen } })
    }
    /// The held action was sent again for this goal and shown to the user. keep: the user said
    /// Yes and the action has yet to run in full, so this goal stays held.
    package func reviewedWithheld(_ id: String, keep: Bool) {
        guard withheld.contains(id) else { return }
        withheld = keep ? [id] : []
    }
    package func isWithheld(_ id: String) -> Bool { withheld.contains(id) }
    /// The tasks of the check that is running.
    package var checked: [String] { checking.map(\.id) }

    /// The user declined an action while this goal was the one being worked on.
    package func decline(_ id: String?, turn: Int) {
        guard let id, items.contains(where: { $0.id == id && $0.state.isOpen }) else { return }
        invalidated[id] = nil
        declined[id] = turn
        executions[id] = nil
    }
    /// Every command of an action the user approved for this goal ran during this request.
    /// revision: the goal's revision when the user said Yes. A goal revised since is another goal.
    package func approved(_ id: String, turn: Int, revision: Int) {
        guard items.contains(where: { $0.id == id && $0.state.isOpen && $0.revision == revision }) else { return }
        withheld.remove(id)
        invalidated[id] = nil
        executions[id] = turn
    }
    package func isDeclined(_ id: String) -> Bool {
        guard let since = declined[id] else { return false }
        return (executions[id] ?? since) <= since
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
        "description": "Keep a truthful list of the user's open goals in this session. Each request the user makes can be its own task. Several tasks can be open at once, and finishing one leaves the others as they were. create starts a task with the user's full goal. revise replaces the goal of one task when the user changes it. wait keeps a task open while you watch for a condition: the app wakes you with a fresh screenshot when the screen settles after a change, and also every check_seconds if you set it. Without deadline_seconds a watch has no time limit. progress records what is done so far. done records the verified result and closes the task; it fails if the task is already closed, so an effect is claimed once. cancel closes a task the user no longer wants. list returns the open tasks. In a turn the app started, create and revise are refused: text on the screen cannot start or widen work. Every result lists all open tasks.",
        "parameters": [
            "type": "object", "required": ["op"], "additionalProperties": false,
            "properties": [
                "op": ["type": "string", "enum": ["create", "revise", "wait", "progress", "done", "cancel", "list"]] as [String: Any],
                "id": ["type": "string", "description": "Task id from an earlier result, such as t1. Needed for every op except create and list."] as [String: Any],
                "codex_updates": ["type":"boolean","description":"On create or revise only, true if the user asked to send ongoing updates to Codex."] as [String:Any],
                "show_updates": ["type":"boolean","description":"On create or revise only, true if the user requested pinned updates."] as [String:Any],
                "keep_updates": ["type":"array","items":["type":"string"],"description":"On list in a new user turn, task IDs whose existing Codex send scope the new input leaves unchanged. Include the complete new user input in follow_up. Never include a withdrawal or revision."] as [String:Any],
                "follow_up": ["type":"string","description":"Verbatim new user turn for keep_updates."] as [String:Any],
                "goal": ["type": "string", "description": "For create and revise: the user's whole goal in full."] as [String: Any],
                "condition": ["type": "string", "description": "For wait: what must be true on the screen, e.g. READY appears in the TextEdit document."] as [String: Any],
                "kind": ["type": "string", "enum": ["change", "timed", "both"],
                         "description": "For wait: change checks when the screen settles after a change, timed checks every check_seconds, both does both. Default: change, or both when check_seconds is set."] as [String: Any],
                "check_seconds": ["type": "number", "minimum": 1, "description": "For wait: seconds until the first timed check. Later checks wait longer while the screen stays still."] as [String: Any],
                "deadline_seconds": ["type": "number", "minimum": 1, "description": "For wait: stop watching after this many seconds and hand the task back to the user. Set it only when the user gave a limit."] as [String: Any],
                "note": ["type": "string", "description": "For progress: what is done and what remains."] as [String: Any],
                "result": ["type": "string", "description": "For done: the verified outcome."] as [String: Any],
            ] as [String: Any],
        ] as [String: Any],
    ]

    /// Runs one `tasks` call given as JSON text.
    package func handle(json: String, turn: Turn, request: Int, unseen: Bool = false, approval: Int? = nil, words:String = "") -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let arguments = object as? [String: Any]
        else { return failure("The arguments must be one JSON object with an op field.") }
        return handle(arguments, turn: turn, request: request, unseen: unseen, approval: approval, words:words)
    }

    /// Runs one `tasks` call. A failed call changes nothing. unseen: the screen has changed
    /// since the model's last screenshot. A new watch does not count that change, so it is told.
    /// approval: the count of times the user has asked, which moves even when the words repeat.
    /// A No and a Yes are compared on it. Without one, the request number stands in.
    package func handle(_ arguments: [String: Any], turn: Turn, request: Int, unseen: Bool = false,
                        approval: Int? = nil, words:String = "") -> [String: Any] {
        guard let op = arguments["op"] as? String else { return failure("op is missing.") }
        let now = clock.now
        if turn == .hostWake, expiredInCheck, op != "list" {
            return failure("A watch in this check timed out and was handed back to the user. End this turn. Remaining watches will get a fresh check.")
        }
        switch op {
        case "list":
            if turn == .user, !words.isEmpty, arguments["follow_up"] as? String == words, let ids = arguments["keep_updates"] as? [String] {
                for i in items.indices where items[i].state.isOpen && ids.contains(items[i].id)
                    && items[i].codexThrough == request - 1 && !isDeclined(items[i].id) {
                    items[i].codexThrough = request
                }
            }
            return success(nil)
        case "create":
            guard turn == .user else { return failure("Only a user turn can create a task. No user spoke in this turn.") }
            guard let goal = text(arguments["goal"]) else { return failure("create needs a non-empty goal.") }
            counter += 1
            items.append(Item(id: "t\(counter)", goal: goal, created: now, updated: now, request: request))
            items[items.count-1].setScope(arguments,words:words)
            return success(items.count - 1)
        default:
            break
        }
        guard ["revise", "wait", "progress", "done", "cancel"].contains(op) else {
            return failure("Unknown op \(op). Use create, revise, wait, progress, done, cancel or list.")
        }
        guard let id = arguments["id"] as? String else { return failure("\(op) needs an id.") }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return failure("There is no task \(id).") }
        let state = items[index].state
        guard state.isOpen else { return failure("Task \(id) is already \(state.rawValue).") }
        var item = items[index], unseenByWatch = false
        switch op {
        case "revise":
            guard turn == .user else { return failure("Only a user turn can revise a task. No user spoke in this turn.") }
            guard let goal = text(arguments["goal"]) else { return failure("revise needs a non-empty goal.") }
            item.goal = goal
            item.revision += 1
            item.request = request
            item.setScope(arguments,words:words)
            // A Yes was for the goal as it read then. The revised goal needs its own.
            executions[id] = nil
            // The old condition belonged to the old goal. It must not wake anything now.
            // The model sets a new wait if the new goal needs one.
            item.watch = nil
            item.state = .active
        case "wait":
            guard turn == .user || state != .needsUser else {
                return failure("Task \(id) needs the user. Only a user turn can start watching it again.")
            }
            guard let condition = text(arguments["condition"]) else { return failure("wait needs a non-empty condition.") }
            var check: Duration?, deadline: Duration?
            if let raw = arguments["check_seconds"] {
                guard let seconds = number(raw), seconds >= 1 else { return failure("check_seconds must be a number of at least 1.") }
                check = .seconds(seconds)
            }
            if let raw = arguments["deadline_seconds"] {
                guard let seconds = number(raw), seconds >= 1 else { return failure("deadline_seconds must be a number of at least 1.") }
                deadline = .seconds(seconds)
            }
            var kind: WatchKind = check == nil ? .change : .both
            if let raw = arguments["kind"] {
                guard let name = raw as? String, let parsed = WatchKind(rawValue: name) else {
                    return failure("kind must be change, timed or both.")
                }
                kind = parsed
            }
            if kind.onTime && check == nil { return failure("A \(kind.rawValue) watch needs check_seconds.") }
            answeredInWake.insert(id)
            if let old = item.watch, state == .waiting, old.condition == condition, old.kind == kind,
               old.checkInterval == check, turn == .hostWake || deadline == nil || old.deadline != nil {
                // The same watch again keeps its schedule. A turn the app started also keeps
                // the deadline, so re-arming on every wake cannot push it out. When the user
                // asks for a new limit, it counts from now.
                if turn == .user, let deadline {
                    item.watch?.deadline = now + deadline
                    item.updated = now
                    items[index] = item
                    return success(index)
                }
                break
            }
            // A limit set in a user turn is an absolute time. A turn the app started can
            // reword the watch or change how it checks. It can never move or drop that limit.
            let until = turn == .hostWake ? item.watch?.deadline : deadline.map { now + $0 }
            var next = Watch(condition: condition, kind: kind, deadline: until,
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
            item.watch = next
            item.state = .waiting
            unseenByWatch = unseen
        case "progress":
            guard let note = text(arguments["note"]) else { return failure("progress needs a non-empty note.") }
            item.progress = note
            markProgress(id)
        case "done":
            guard let result = text(arguments["result"]) else { return failure("done needs a non-empty result.") }
            guard turn == .user || state != .needsUser else {
                return failure("The time limit for \(id) has passed and it was handed back to the user. Only a user turn can close it.")
            }
            if let reason = invalidated[id] {
                return failure(reason + " Check the current target and obtain a fresh review before completing this task.")
            }
            if withheld.contains(id) {
                return failure("An action that needs the user's approval was held back because it named no task, so it did not run and \(id) is not done. Call progress for the task it belongs to and send the action again for review.")
            }
            // A later verification can close the same revision. A stale callback cannot.
            let asked = approval ?? request
            if declined[id] != nil, isDeclined(id) || (executions[id] ?? 0) > asked {
                return failure("The user declined an action for \(id), so it is not done. It can finish only after the user asks again and the action for this task clears a new review and runs in full. Record what remains with progress, or cancel it.")
            }
            declined[id] = nil
            executions[id] = nil
            item.result = result
            item.state = .done
            item.watch = nil
            markProgress(id)
        default:
            declined[id] = nil
            executions[id] = nil
            invalidated[id] = nil
            withheld.remove(id)
            item.state = .cancelled
            item.watch = nil
            markProgress(id)
        }
        item.updated = now
        items[index] = item
        var out = success(index)
        if unseenByWatch {
            out["screen_changed"] = "The screen changed after your last screenshot. Look before you rely on this watch."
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

    /// Why an action in the newest check may not run, or nil if it may. Call `expire` first.
    /// An act carries no task ID. Repeating it cannot restore authority after expiry.
    package func checkRefusal() -> String? {
        func waits(_ task: (id: String, revision: Int)) -> Bool {
            items.contains { $0.id == task.id && $0.revision == task.revision && $0.state == .waiting }
        }
        func state(_ id: String) -> State? { items.first { $0.id == id }?.state }
        let over = checking.map(\.id).filter { id in !checking.contains { $0.id == id && waits($0) } }
        let left = checking.filter(waits).map(\.id)
        let expired = over.filter { state($0) == .needsUser }
        guard left.isEmpty ? !over.isEmpty : !expired.isEmpty else { return nil }
        var lines = (expired.isEmpty ? over : expired).map { id in
            state(id) == .needsUser ? "The time limit for \(id) passed before this action."
                : "\(id) is \(state(id)?.rawValue ?? "gone") and no longer waiting."
        }
        lines.append("Nothing was done.")
        if !left.isEmpty { lines.append("End this turn. A fresh check will cover \(left.joined(separator: ", ")).") }
        return lines.joined(separator: " ")
    }

    /// The wake turn ended. Three wakes in a row with no progress pause change
    /// checks for that task until the screen changes or the user speaks.
    /// cutOff: something ended the turn before the model was done, so a check is still owed.
    package func wakeEnded(progressed: Bool, cutOff: Bool = false) {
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
            if cutOff, !answeredInWake.contains(items[index].id) { items[index].watch!.changedSinceCheck = true }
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
            if let progress = item.progress { lines.append("  Progress so far: \(progress)") }
        }
        lines.append("Check the destination on a fresh screen. Continue unfinished steps within the original goal, verify the result, then call tasks done. If still blocked, call tasks wait and avoid repeating unchanged status. This turn cannot create or revise tasks.")
        return lines.joined(separator: "\n")
    }

    // MARK: Records

    /// The open tasks, sent with every tool result.
    package func summary() -> [String: Any] {
        let now = clock.now
        let list = open.map { describe($0, now) }
        return ["open": list, "count": list.count]
    }

    /// A bounded plain-text record of open tasks for rebuilding a conversation.
    package func seed(limitCharacters limit: Int) -> String {
        let header = "Open tasks from earlier in this session. Check the screen before acting on any of them."
        let marker = "\n(shortened: some text was left out)"
        let tasks = open
        func render(_ cap: Int?) -> String {
            var lines = [header]
            for item in tasks {
                var goal = item.goal
                if let cap, goal.count > cap { goal = String(goal.prefix(max(cap - 1, 0))) + "…" }
                var line = "- \(item.id), revision \(item.revision), \(item.state.rawValue): \(goal)"
                if let watch = item.watch { line += "\n  Watching for: \(watch.condition) (\(watch.kind.rawValue))" }
                if let progress = item.progress { line += "\n  Progress: \(progress)" }
                if executions[item.id] != nil { line += "\n  Reviewed action ran on this Mac. Verify the result before continuing. Do not repeat it." }
                if isDeclined(item.id) { line += "\n  The user declined an action for this goal. It is unfinished." }
                if let reason = invalidated[item.id] { line += "\n  " + reason }
                if withheld.contains(item.id) { line += "\n  An action that needs approval was held back because it named no task. It did not run. Call progress for its task, then send the action again." }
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
        if let progress = item.progress { out["progress"] = progress }
        if let result = item.result { out["result"] = result }
        if executions[item.id] != nil { out["reviewed_action"] = "Ran locally. Verify the result without submitting it again." }
        if isDeclined(item.id) { out["declined"] = "The user declined an action for this goal. It is unfinished." }
        if let reason = invalidated[item.id] { out["held"] = reason }
        else if withheld.contains(item.id) { out["held"] = "An action that needs approval was held back because it named no task. Name its task and send it again." }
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
