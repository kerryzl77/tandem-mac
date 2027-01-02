// Ordered client requests and their service responses, scoped to the active
// instruction. Live can delegate a spoken turn while an earlier request is
// still in flight. Pairing identifies one possible origin. Only accepting
// work can discharge other outstanding attempts for that instruction.
struct ResponseLedger {
    private(set) var epoch = 0
    private(set) var revision = 0
    mutating func interrupt() { epoch += 1; unnamedSpeech = false }
    // keepingAll: words alone replace nothing, so every open create goes along, delegated or not.
    mutating func beginRequest(keepingContinuations: Bool = false, keepingAll: Bool = false) {
        let current = isCurrent
        func moved(_ entry: Pending) -> Pending {
            guard current(entry), keepingAll || keepingContinuations && entry.continuing else { return entry }
            var entry = entry
            entry.request += 1
            return entry
        }
        waiting = waiting.map(moved)
        claims = claims.mapValues(moved)
        revision += 1
    }

    // heard: the user spoke after this create.
    // replacement: a silence retry, sent in place of earlier creates of its turn.
    struct Pending {
        let epoch: Int, serial: Int, replacement: Bool
        var request: Int
        let continuing: Bool       // Follows a tool result, which Live never delegates.
        let sent: ContinuousClock.Instant
        let knew: Int              // Words the model had been given when this went out.
        let check: Bool            // Asked for a check of the app's own.
        var heard = false
    }
    private(set) var creates = 0
    // A check's create was dropped from the queue when the user's own response acted. Its reply can still
    // come, and it takes the place of the user's next one.
    private(set) var checkDischarged = false
    mutating func checkReplied() { checkDischarged = false }
    private(set) var ambiguous = false   // Creates were collapsed, so late answers have no entry.
    private var waiting = [Pending]()
    private var claims = [String:Pending]()   // Delegated, but not created yet.
    private var pairs = [String:Bool]()       // Every known ID, true if a client create asked for it.
    private(set) var announced = Set<String>()
    private var unnamedSpeech = false

    var isEmpty: Bool { waiting.isEmpty }
    var hasCurrent: Bool { waiting.contains(where:isCurrent) }
    var expectsContinuation: Bool { waiting.first?.continuing != false }
    var onlyContinuations: Bool { waiting.allSatisfy(\.continuing) }
    // The newest create follows a tool result of the request now open.
    var awaitsResultReply: Bool { waiting.last.map { $0.continuing && isCurrent($0) } == true }
    // Only bring forward a pending recheck. Never delay its original timer,
    // repeat a retry already issued, or replace a tool continuation.
    func canExpediteRecheck(_ serial: Int?, after deadline: ContinuousClock.Instant, timeout: Duration) -> Bool {
        guard let latest = waiting.last, latest.serial == serial, isCurrent(latest) else { return false }
        return deadline < latest.sent + timeout
    }
    func expired(before since: ContinuousClock.Instant) -> Bool {
        waiting.allSatisfy { !isCurrent($0) && $0.sent <= since }
    }
    mutating func heardWords() {
        for i in waiting.indices { waiting[i].heard = true }
        for id in claims.keys { claims[id]?.heard = true }
    }
    mutating func issue(replacing: Bool, continuing: Bool, at time: ContinuousClock.Instant, knew: Int = 0, check: Bool = false) {
        // Two attempts now share one possible response. Require proof of
        // the newest frame immediately, even before a reply is accepted.
        if replacing { ambiguous = true }
        creates += 1
        waiting.append(Pending(epoch:epoch,serial:creates,replacement:replacing,request:revision,
                               continuing:continuing,sent:time,knew:knew,check:check))
        if check { checkDischarged = false }
    }
    func claimed(_ id: String) -> Bool { claims[id] != nil }
    func claimedCreate(_ id: String) -> Int? { claims[id]?.serial }
    mutating func passClaim(from old: String, to id: String) {
        claims[id] = claims.removeValue(forKey:old)
        pairs[old] = false
        pairs[id] = true
    }
    func matched(_ id: String) -> Bool? { pairs[id] }
    mutating func ignore(_ id: String) { pairs[id] = false }
    mutating func restore(_ id: String) { announced.insert(id) }
    mutating func end(_ id: String) { announced.remove(id) }

    func isCurrent(_ entry: Pending) -> Bool {
        entry.epoch == epoch && entry.request == revision
    }

    // A create that waits on this Mac can be replaced before the service ever sees it.
    func awaits(_ serial: Int) -> Bool { waiting.contains { $0.serial == serial && isCurrent($0) } }
    mutating func withdraw(_ serial: Int) -> Pending? {
        waiting.firstIndex { $0.serial == serial }.map { waiting.remove(at:$0) }
    }

    // Some creates are never answered, and a leftover entry would shift every
    // later pairing. Drop one only when its own turn was answered: by a response
    // to its retry, or by an accepted tool call. Entries from an earlier epoch or request
    // stay, so their responses are still recognised and retired.
    mutating func collapse(through serial: Int) {
        let before = waiting.count
        let current = isCurrent
        if waiting.contains(where:{ $0.check && current($0) && $0.serial <= serial }) { checkDischarged = true }
        waiting.removeAll { current($0) && $0.serial <= serial }
        if waiting.count < before { ambiguous = true }
    }

    // Live delegates a typed create too, before that response is created. The
    // event does not say whether text or speech caused it. Words heard since the
    // create mean speech: leave the entry for the create's own response.
    // words: said since the last spoken turn. Live never delegates a create that follows a tool
    // result, so with only those open the delegation is for the words.
    mutating func pairDelegation(_ id: String?, words: Bool = false) -> Bool {
        if let id, let known = pairs[id] { return known }
        let spoken = waiting.contains(where:\.heard) || words && !waiting.isEmpty && onlyContinuations
        if spoken {
            for i in waiting.indices {
                // The service handed the newer words over. That response replaces what was open.
                if waiting[i].heard, !waiting[i].continuing { waiting[i].request = -1 }
                waiting[i].heard = false
            }
            if id == nil { unnamedSpeech = true }
        }
        guard let id else { return false }
        announced.insert(id)
        if !spoken, !waiting.isEmpty { claims[id] = waiting.removeFirst() }
        pairs[id] = claims[id] != nil
        // The same for one delegated before the words that has not begun.
        if claims[id] == nil {
            for (old,entry) in claims where entry.heard && !entry.continuing { claims[old]?.request = -1 }
        }
        return claims[id] != nil
    }

    mutating func pairResponse(_ id: String) -> Pending? {
        announced.remove(id)
        var entry = claims.removeValue(forKey:id)
        if entry == nil, pairs[id] == nil {
            if !unnamedSpeech, !waiting.isEmpty { entry = waiting.removeFirst() }
            unnamedSpeech = false
            pairs[id] = entry != nil
        }
        return entry
    }

    // A tool-free response can also answer an earlier request and its retry.
    // A discarded response must leave the other attempts in the queue.
    mutating func acceptReply(through horizon: Int) {
        if let retry = waiting.last(where:{ $0.replacement && isCurrent($0) && $0.serial <= horizon }) {
            collapse(through:retry.serial)
        }
    }
}
