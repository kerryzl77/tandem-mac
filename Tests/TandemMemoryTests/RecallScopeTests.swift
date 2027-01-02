import Foundation
import Testing
@testable import TandemMemory

@Test(arguments:[true, false])
func preferenceLookupBeyondBriefing(asked: Bool) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    var time = Date()
    let first = try MemoryStore(directory: directory, enabled: true, now: { time.addTimeInterval(2); return time })
    let save = MemoryTools(store: first, session: "earlier")
    let id = try #require(save.handle("remember", arguments:
        #"{"text":"I usually prefer nonstop flights","asked":\#(asked)}"#)["id"] as? String)
    try first.remember("Filing cabinet", origin: .user, session: "other")
    for i in 1...13 { try first.remember("Printer \(i)", origin: .user, session: "other") }
    let store = try MemoryStore(directory: directory, enabled: true)
    #expect(store.briefing(includeTasks: false)?.contains("nonstop") == false)
    let tools = MemoryTools(store: store, session: "new")
    let query = #"{"query":"nonstop"}"#
    func notes(_ json: String) -> [String] {
        let answer = tools.handle("recall", arguments: json)
        return (answer["notes"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []
    }
    #expect(notes(query) == ["I usually prefer nonstop flights"])
    #expect(tools.handle("recall", arguments: query)["authority"] as? String == "none")
    #expect(notes(#"{"query":"favorite airport"}"#).isEmpty)
    #expect(notes("{}").isEmpty)
    try store.edit(id, text: "Connections are fine")
    #expect(notes(query).isEmpty)
    #expect(notes(#"{"query":"connections"}"#) == ["Connections are fine"])
    try store.forget(id)
    let next = try MemoryStore(directory: directory, enabled: true)
    #expect(next.recall("connections").notes.isEmpty)
    try next.setEnabled(false)
    let off = MemoryTools(store: next, session: "off").handle("recall", arguments: query)
    #expect(off["status"] as? String == "failed" && off["notes"] == nil)
}

@Test func recallRespectsFileEditsDuringASession() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try MemoryStore(directory: directory, enabled: true)
    let note = try store.remember("Prefer the Maple printer", origin: .user, session: "previous")
    let tools = MemoryTools(store: store, session: "current")
    let editor = try MemoryStore(directory: directory, enabled: true)
    try editor.forget(note.id)
    let result = tools.handle("recall", arguments: #"{"query":"Maple"}"#)
    #expect((result["notes"] as? [[String: Any]])?.isEmpty == true)
    #expect((tools.handle("recall", arguments: #"{"query":"..."}"#)["status"] as? String) == "failed")
}

@Test func newestInsertWinsWhenSavedTimesTie() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date()
    let store = try MemoryStore(directory: directory, enabled: true, now: { now })
    for n in 1...15 {
        try store.remember("Notebook \(n)", origin: .user, session: "s")
        let id = try #require(store.begin("Report \(n)", session: "s"))
        store.finish(id, reason: .success)
    }
    let next = try MemoryStore(directory: directory, enabled: true, now: { now })
    let found = next.recall("", limit: 1)
    #expect(found.notes.first?.text == "Notebook 15")
    #expect(found.tasks.first?.title == "Report 15")
    #expect(next.briefing(includeTasks: false)?.contains("Notebook 15") == true)
}

@Test func recallCannotOverwriteAnEditInFlight() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    var onRead: (() -> Void)?
    let store = try MemoryStore(directory:folder, enabled:true, now:{ onRead?(); return Date() })
    try store.remember("Use green paper",origin:.user,session:"prior")
    let original = try Data(contentsOf:store.file)
    let changed = Data(String(decoding:original,as:UTF8.self).replacingOccurrences(of:"green",with:"blue").utf8)
    try (original + Data([10])).write(to:store.file,options:.atomic)
    onRead = { try! changed.write(to:store.file,options:.atomic) }
    let tools = MemoryTools(store:store,session:"fresh")
    let result = tools.handle("recall",arguments:#"{"query":"paper"}"#)
    onRead = nil
    #expect(try Data(contentsOf:store.file) == changed)
    #expect(!String(describing:result).contains("green"))
    let next = tools.handle("recall",arguments:#"{"query":"paper"}"#)
    #expect((next["notes"] as? [[String:Any]])?.first?["text"] as? String == "Use blue paper")
}

@Test(arguments:["invalid","note","task"])
func recallLeavesExternalEditsPrivate(kind:String) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true)
    let note = try store.remember("Use blue paper",origin:.user,session:"prior")
    let task = try #require(store.begin("Pick a notebook",session:"prior"))
    let raw = try String(contentsOf:store.file,encoding:.utf8)
    let marker = "password: synthetic_test_only"
    let edited = kind == "invalid" ? Data("{".utf8) :
        Data(raw.replacingOccurrences(of:kind == "note" ? note.id : task, with:marker).utf8)
    try edited.write(to:store.file,options:.atomic)
    let tools = MemoryTools(store:store,session:"fresh")
    let result = tools.handle("recall",arguments:#"{"query":"","history":true}"#)
    #expect(!String(describing:result).contains(marker))
    #expect(try Data(contentsOf:store.file) == edited)
    if kind == "invalid" {
        #expect(result["status"] as? String == "failed")
        #expect(!String(describing:result).contains("paper"))
    } else {
        #expect((result["tasks"] as? [[String:Any]])?.count == (kind == "note" ? 1 : 0))
        #expect((result["notes"] as? [[String:Any]])?.count == (kind == "task" ? 1 : 0))
    }
}

@Test func recallExpiresUnchangedHistory() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    var time = Date(timeIntervalSince1970:1_800_000_000)
    let store = try MemoryStore(directory:folder,enabled:true,now:{ time })
    try store.remember("Use plain paper",origin:.user,session:"earlier")
    let id = try #require(store.begin("Plan a trip",session:"earlier"))
    store.finish(id,reason:.paused)
    let tools = MemoryTools(store:store,session:"fresh")
    let query = #"{"query":"","history":true}"#
    time += MemoryStore.taskRetention
    let visible = tools.handle("recall",arguments:query)
    #expect((visible["tasks"] as? [[String:Any]])?.first?["id"] as? String == id)
    time += 1
    let result = tools.handle("recall",arguments:query)
    #expect((result["tasks"] as? [[String:Any]])?.isEmpty == true)
    #expect((result["notes"] as? [[String:Any]])?.first?["text"] as? String == "Use plain paper")
}
