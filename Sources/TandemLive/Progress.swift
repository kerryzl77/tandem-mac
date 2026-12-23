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
    private var settled = false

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
        lastOK = !result.results.isEmpty && result.results.allSatisfy { $0 == .ok }
        if approved { pending = true }
        else if act.frame_id == lookID && lastOK { pending = false }
        lookID = nil
    }

    var problem: String? {
        guard lastOK else { return "The last action failed. Check what happened before answering." }
        guard settled else { return "The screen is still changing. Check the settled result." }
        return nil
    }
}
