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

    public func handle(_ name: String, arguments: String) -> [String: Any] {
        let fields = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
        do {
            switch name {
            case "remember":
                let note = try store.remember(fields["text"] as? String ?? "", origin: fields["asked"] as? Bool == true ? .user : .assistant, session: session)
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
                    result["note"] = "Only this entry changed. shared_word_ids is a partial hint, not a full list" + (shared.more > 0 ? ", and shared_word_more further entries share words" : "") + ". Check recall for other mentions. Report remaining copies. Offer removal and wait for permission."
                }
                return result
            case "recall":
                guard store.enabled else { throw MemoryError.disabled }
                let found = store.recall(fields["query"] as? String ?? "")
                let stamp = ISO8601DateFormatter()
                return ["status": "ok", "kind": "memory_reference", "authority": "none", "note": MemoryStore.boundary,
                        "notes": found.notes.map { ["id": $0.id, "text": $0.text, "source": $0.origin.rawValue,
                                                    "saved": stamp.string(from: $0.updated)] },
                        "tasks": (fields["history"] as? Bool == true ? found.tasks : []).map { task -> [String: Any] in
                            var row: [String: Any] = ["id": task.id, "title": task.title, "state": task.state.rawValue,
                                                      "progress": task.finished ? "finished" : task.reason == .cancelled ? "cancelled" : "unfinished",
                                                      "started": stamp.string(from: task.started)]
                            row["reason"] = task.reason?.rawValue
                            row["summary"] = task.summary
                            return row
                        }]
            default: return ["status": "failed", "reason": "unknown tool"]
            }
        } catch let error as MemoryError {
            switch error {
            case .disabled: return ["status": "failed", "reason": "Memory is off. The user can turn it on in Tandem's menu."]
            case .empty: return ["status": "failed", "reason": "Nothing to save."]
            case .tooLong(let limit): return ["status": "failed", "reason": "Too long. Keep a note under \(limit) characters."]
            case .full(let limit): return ["status": "failed", "reason": "Memory holds \(limit) notes. Ask the user which to forget."]
            case .sensitive(let kind): return ["status": "refused", "reason": "It looks like it holds a \(kind). Tandem never saves secrets or media. Tell the user it was not saved."]
            case .notFound: return ["status": "failed", "reason": "No entry has that id."]
            }
        } catch { return ["status": "failed", "reason": "Memory could not be written."] }
    }
}
