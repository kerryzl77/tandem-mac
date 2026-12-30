// Ordered client requests and their service responses, scoped to the active
// instruction. Live can delegate a spoken turn while an earlier request is
// still in flight. Pairing identifies one possible origin. Only accepting
// work can discharge other outstanding attempts for that instruction.
struct ResponseLedger {
    private(set) var epoch = 0
    private(set) var revision = 0
    mutating func interrupt() { epoch += 1; unnamedSpeech = false }
    mutating func beginRequest() { revision += 1 }

    // heard: the user spoke after this create.
    // replacement: a silence retry, sent in place of earlier creates of its turn.
    struct Pending {
        let epoch: Int, request: Int, serial: Int, replacement: Bool
        let continuing: Bool       // Follows a tool result, which Live never delegates.
        let sent: ContinuousClock.Instant
        var heard = false
    }
    private(set) var creates = 0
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
    func expired(before since: ContinuousClock.Instant) -> Bool {
        waiting.allSatisfy { !isCurrent($0) && $0.sent <= since }
    }
    mutating func heardWords() {
        for i in waiting.indices { waiting[i].heard = true }
    }
    mutating func issue(replacing: Bool, continuing: Bool, at time: ContinuousClock.Instant) {
        // Two attempts now share one possible response. Require proof of
        // the newest frame immediately, even before a reply is accepted.
        if replacing { ambiguous = true }
        creates += 1
        waiting.append(Pending(epoch:epoch,request:revision,serial:creates,
                               replacement:replacing,continuing:continuing,sent:time))
    }
    func claimed(_ id: String) -> Bool { claims[id] != nil }
    func matched(_ id: String) -> Bool? { pairs[id] }
    mutating func ignore(_ id: String) { pairs[id] = false }
    mutating func restore(_ id: String) { announced.insert(id) }
    mutating func end(_ id: String) { announced.remove(id) }

    func isCurrent(_ entry: Pending) -> Bool {
        entry.epoch == epoch && entry.request == revision
    }

    // Some creates are never answered, and a leftover entry would shift every
    // later pairing. Drop one only when its own turn was answered: by a response
    // to its retry, or by an accepted tool call. Entries from an earlier epoch or request
    // stay, so their responses are still recognised and retired.
    mutating func collapse(through serial: Int) {
        let before = waiting.count
        let current = isCurrent
        waiting.removeAll { current($0) && $0.serial <= serial }
        if waiting.count < before { ambiguous = true }
    }

    // Live delegates a typed create too, before that response is created. The
    // event does not say whether text or speech caused it. Words heard since the
    // create mean speech: leave the entry for the create's own response.
    mutating func pairDelegation(_ id: String?) -> Bool {
        if let id, let known = pairs[id] { return known }
        let spoken = waiting.contains(where:\.heard)
        if spoken {
            for i in waiting.indices { waiting[i].heard = false }
            if id == nil { unnamedSpeech = true }
        }
        guard let id else { return false }
        announced.insert(id)
        if !spoken, !waiting.isEmpty { claims[id] = waiting.removeFirst() }
        pairs[id] = claims[id] != nil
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
