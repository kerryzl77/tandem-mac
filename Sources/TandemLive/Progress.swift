import Foundation
import TandemCore
import TandemInput

extension Act {
    // A delay changes timing, not the work being attempted.
    var work: [Command?] {
        commands.filter { if case .wait = $0 { return false }; return true }
    }
}

// What became of each action that went to review. The record outlives a takeover and a lost
// connection. It ends when an answer has gone out and a later request brings its own actions.
struct ReviewedActions {
    private var list = [(outcome:BatchResult.Reach, request:Int)]()
    private var reported = false

    mutating func record(_ outcome: BatchResult.Reach, request: Int) {
        if reported, list.last?.request != request { list = [] }
        reported = false
        list.append((outcome,request))
    }
    mutating func answered() { reported = true }
    // Request numbers start again on a new connection. Only the running request keeps its number.
    mutating func carry(from old: Int, to new: Int) {
        for i in list.indices { list[i].request = list[i].request == old ? new : -1 }
    }

    // Added to the app's own sentence about a refused or held action, which would otherwise be
    // the whole answer. That action is never in this list, and nothing reviewed runs after it.
    func earlier(_ request: Int) -> String? {
        let past = list.filter { !reported || $0.request == request }
        let ran = past.filter { $0.outcome == .ran }.count
        var text = ran == 0 ? "" : ran == 1 ? " Separately, an earlier reviewed action ran."
            : " Separately, \(ran) earlier reviewed actions ran."
        if past.contains(where:{ $0.outcome.partial }) { text += " An earlier reviewed action ran in part." }
        if past.contains(where:{ $0.outcome == .unknown }) {
            text += " An earlier reviewed action may have run."
        }
        return text.isEmpty ? nil : text
    }
}

struct Progress {
    // What reviewed actions did stays on record when the rest starts again.
    var reviewed = ReviewedActions()
    var request = 0
    mutating func reset() {
        let kept = (reviewed,request)
        self = Progress()
        (reviewed,request) = kept
    }
    // An action reached the executor since the last answer.
    private(set) var acted = false

    mutating func observe(_ result: BatchResult, act: Act?, frame: String, stable: Bool,
                          approved: Bool = false, recorded: Bool = false, look: Bool = false) {
        if look { return }
        guard let act else { return }
        acted = true
        if approved, !recorded { reviewed.record(result.reach(),request:request) }
    }
}

extension BatchResult {
    // How far an approved batch got.
    enum Reach: Equatable {
        case ran, part(Int), nothing, unknown
        var partial: Bool { if case .part = self { true } else { false } }
    }
    // posted: whether any input left Tandem during this call.
    func reach(posted: Bool = true) -> Reach {
        if ranBefore > 0, skippedWithoutInput { return .nothing }
        let done = results.filter { $0 == .ok }.count
        if done > 0 { return done == results.count ? .ran : .part(done) }
        if results.isEmpty { return .unknown }
        let refused = (posted_characters ?? 0) == 0 && results.allSatisfy { $0 == .stale || $0 == .skipped || $0 == .invalid }
        return refused || !posted ? .nothing : .unknown
    }
    // One card covers one press. What stood behind a press that ran is left out, and the press is no less certain.
    package var pressRan: Bool {
        if let press { return results.indices.contains(press) && results[press] == .ok }
        return !results.isEmpty && results.allSatisfy { $0 == .ok }
    }
    // The press that ran and the one left out behind it because the card was used up. Which of them was to send is
    // unknown. A click with a Return left out behind it names a button that sends, see `press`.
    package func leftOut(of act: Act) -> (ran: String, left: String)? {
        func name(_ command: Command?) -> String? {
            switch command {
            case .click?: "click"
            case .key(let keys)?: ["return","enter"].contains(keys.last ?? "") ? "Return" : nil
            default: nil
            }
        }
        guard let press, pressRan, act.commands.indices.contains(press) else { return nil }
        let ran = name(act.commands[press]) ?? "key"
        let rest = zip(act.commands,results).dropFirst(press + 1).filter { $1 == .skipped }.compactMap { name($0.0) }
        guard let left = rest.first, ran != "click" || !rest.contains("Return") else { return nil }
        return (ran,left)
    }
    // A click used up its card and the Return that was to send stayed out.
    package var clickOnly: Bool {
        let done = results.prefix { $0 == .ok }.count
        return press == nil && done > ranBefore && done < results.count && results.dropFirst(done).allSatisfy { $0 == .skipped }
    }
    // A card opened behind open_app and nobody approved it. What had run before the card stands, the rest did not run.
    mutating func putBehind(_ first: BatchResult) {
        let ran = first.results.prefix { $0 == .ok }.count
        guard ran > 0, ran < results.count else { return }
        results.replaceSubrange(..<ran,with:Array(repeating:.ok,count:ran))
        posted_characters = first.posted_characters
        note = [first.note,note.map { $0.replacingOccurrences(of:"It did not run.",with:"The rest did not run.") },
                "The commands before the card ran."].compactMap { $0 }.joined(separator:" ")
    }
    // Judged by what its card decided. Commands that ran before the card are no part of it.
    package var skippedWithoutInput: Bool {
        results.count > ranBefore && (ranBefore > 0 || (posted_characters ?? 0) == 0) &&
            results.dropFirst(ranBefore).allSatisfy { $0 == .stale || $0 == .skipped || $0 == .invalid }
    }
}
