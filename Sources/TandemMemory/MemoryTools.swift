import Foundation

// The model's four memory tools. Results are plain data for a tool output.
// Each note says who saved it, so the user can tell automatic notes apart.
// Each task says whether it finished.
public struct MemoryTools {
    public static let names: Set<String> = ["remember", "recall", "forget", "revise"]
    public let store: MemoryStore
    public let session: String
    public init(store: MemoryStore, session: String) {
        self.store = store
        self.session = session
    }

    public func handle(_ name: String, arguments: String, excludingTask: String? = nil, record: String? = nil) -> [String: Any] {
        do {
            if name == "recall" {
                guard store.enabled else { throw MemoryError.disabled }
                return recall(arguments, excludingTask: excludingTask)
            }
            let fields = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
            switch name {
            case "remember":
                let note = try store.remember(fields["text"] as? String ?? "", origin: fields["asked"] as? Bool == true ? .user : .assistant, session: session, record: record)
                return ["status": "saved", "id": note.id, "source": note.origin.rawValue]
            case "revise", "forget":
                let id = fields["id"] as? String ?? ""
                let shared = try store.idsSharingWords(with: id)
                var result: [String: Any] = ["scope": "one_entry", "id": id]
                if name == "revise" {
                    let note = try store.edit(id, text: fields["text"] as? String ?? "")
                    result["status"] = "revised"
                    result["source"] = note.origin.rawValue
                } else {
                    try store.forget(id)
                    result["status"] = "forgotten"
                }
                if !store.tasks.isEmpty || store.notes.contains(where: { $0.id != id }) {
                    result["shared_word_ids"] = shared.ids
                    if shared.more > 0 { result["shared_word_more"] = shared.more }
                    result["note"] = "Only this entry changed. shared_word_ids is a partial hint, not a full list" + (shared.more > 0 ? ", and shared_word_more further entries share words" : "") + "."
                }
                return result
            default: return ["status": "failed", "reason": "unknown tool"]
            }
        } catch let error as MemoryError {
            switch error {
            case .disabled: return ["status": "failed", "reason": "Memory is off. The user can turn it on in Tandem's menu."]
            case .empty: return ["status": "failed", "reason": "Nothing to save."]
            case .tooLong(let limit): return ["status": "failed", "reason": "Too long. A note holds up to \(limit) characters."]
            case .full(let limit): return ["status": "failed", "reason": "Memory is full. It holds \(limit) notes."]
            case .sensitive(let kind): return ["status": "refused", "reason": "It looks like it holds a \(kind). Tandem never saves secrets or media, so it was not saved."]
            case .notFound: return ["status": "failed", "reason": "No entry has that id."]
            }
        } catch { return ["status": "failed", "reason": "Memory could not be written."] }
    }

    private func recall(_ arguments: String, excludingTask: String?) -> [String: Any] {
        // Decode strictly. A missing query must never become an empty
        // search, or a numeric argument grant access to task history.
        struct Search: Decodable {
            let query: String
            let history: Bool?
        }
        func searchable(_ text: String) -> Bool { text.contains { $0.isLetter || $0.isNumber } }
        guard let search = try? JSONDecoder().decode(Search.self, from: Data(arguments.utf8)),
              search.query.isEmpty || searchable(search.query) else {
            return ["status": "failed", "reason": "query is search words, or an empty string for recent entries. history is a Boolean."]
        }
        do { try store.refreshForReading() }
        catch { return ["status": "failed", "reason": "Could not refresh saved memory.", "notes": [], "tasks": []] }
        let history = search.history == true
        let found = store.recall(search.query, includeTasks: history, excludingTask: excludingTask)
        var result: [String: Any] = ["status": "ok", "kind": "memory_reference", "authority": "none", "note": MemoryStore.boundary]
        let stamp = ISO8601DateFormatter()
        result["notes"] = found.notes.map { note -> [String: Any] in
            var row: [String: Any] = ["id": note.id, "text": note.text, "source": note.origin.rawValue, "saved": stamp.string(from: note.updated)]
            row["tandem_record"] = note.record
            return row
        }
        result["tasks"] = found.tasks.map { task -> [String: Any] in
            var row: [String: Any] = ["id": task.id, "title": task.title, "state": task.state.rawValue,
                                      "progress": task.finished ? "finished" : task.unverified == true ? "reported, unverified" : task.reason == .cancelled ? "cancelled" : "unfinished",
                                      "started": stamp.string(from: task.started)]
            row["reason"] = task.reason?.rawValue
            row["goal"] = task.goal
            row["send_to"] = task.sendTo
            row[task.progressBeforeChange == true ? "earlier_progress" : "latest_progress"] = task.progress
            let earlier = task.watchBeforeChange == true ? "earlier_" : ""
            row[earlier + "condition"] = task.condition
            if let deadline = task.deadline {
                row[earlier + "deadline"] = stamp.string(from: deadline)
                row[earlier + "deadline_in_seconds"] = store.remaining(deadline)
                row[earlier + "deadline_passed"] = store.passed(deadline)
            }
            if task.unverified != true { row["tandem_record"] = task.record }
            row["summary"] = task.summary
            if task.summary != nil { row["summary_written_by"] = "assistant" }
            return row
        }
        return result
    }
}
