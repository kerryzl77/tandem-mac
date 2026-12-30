import Foundation
import TandemCore
import TandemInput

struct Progress {
    private var last: [Command?] = []
    private var identical = 0
    private var pending = false
    private var waits = 0
    private var lookID: String?
    private var lastOK = false
    // Independent work can succeed after a failed reviewed step. Keep its
    // outcome until the completion check for this turn has run.
    private var reviewedFailure = false
    private var settled = false
    // An action reached the executor since the last answer, so its result is still owed a check.
    private(set) var acted = false

    mutating func refusal(_ act: Act) -> String? {
        // Neither a look nor inserting a wait buys another identical retry.
        let work = act.commands.filter { if case .wait = $0 { return false }; return true }
        if work.isEmpty {
            if let reason = refuseWait() { return reason }
        } else {
            waits = 0
            identical = work == last ? identical + 1 : 1
            last = work
            if identical > 3 { return "Retry limit reached. Choose another approach." }
        }
        if pending && !work.isEmpty && act.frame_id != lookID {
            // Switching apps cannot repeat the prior submission. Keep the
            // pending check for subsequent input, including a second Return.
            if work.count == 1, case .openApp = work[0], act.review == nil { return nil }
            return "Inspect the effect with look before repeating a consequential action."
        }
        return nil
    }

    // Watching for a change is a wait too.
    mutating func refuseWait() -> String? {
        waits += 1
        return waits > 3 ? "Wait limit reached. Reassess progress." : nil
    }

    mutating func observe(_ result: BatchResult, act: Act?, frame: String, stable: Bool,
                          approved: Bool = false, look: Bool = false) {
        settled = stable
        if look {
            lookID = stable ? frame : nil
            return
        }
        guard let act else { lastOK = true; return }
        acted = true
        lastOK = !result.results.isEmpty && result.results.allSatisfy { $0 == .ok }
        if approved {
            pending = true
            if !lastOK { reviewedFailure = true }
        }
        else if act.frame_id == lookID && lastOK { pending = false }
        lookID = nil
    }

    var problem: String? {
        if reviewedFailure {
            return "A reviewed action failed or ran only in part. Verify the outcome at the destination. Report any uncertainty without repeating it."
        }
        guard lastOK else { return "The last action failed. Check what happened before answering." }
        guard settled else { return "The screen is still changing. Check the settled result." }
        return nil
    }
}
