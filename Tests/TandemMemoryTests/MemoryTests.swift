import Foundation
import Testing
@testable import TandemMemory

// Every value here is made up. No test reads a real session or the real store.

private func folder() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("tandem-memory-test-" + UUID().uuidString)
}

private func store(_ directory: URL, enabled: Bool = true, at time: Date = Date(timeIntervalSince1970: 1_800_000_000)) throws -> MemoryStore {
    var next = 0, clock = time
    return try MemoryStore(directory: directory, enabled: enabled, now: { clock += 1; return clock },
                           newID: { next += 1; return "m\(next)" })
}

@Test func offByDefaultWritesNothing() throws {
    let directory = folder()
    let memory = try store(directory, enabled: false)
    #expect(throws: MemoryError.disabled) { try memory.remember("Likes window seats", origin: .user, session: "s1") }
    #expect(memory.begin("Book a table", session: "s1") == nil)
    #expect(memory.briefing() == nil && memory.recall("").notes.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
}

@Test func noteSurvivesANewSession() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = try store(directory)
    let note = try first.remember("  The test printer is called Maple  ", origin: .user, session: "s1")
    #expect(note.text == "The test printer is called Maple")

    let second = try store(directory)
    #expect(second.notes == [note])
    #expect(second.recall("printer maple").notes == [note])
    #expect(second.recall("plotter").notes.isEmpty)
    #expect(second.briefing()?.contains("Note: The test printer is called Maple") == true)
}

@Test func editAndDelete() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    let note = try memory.remember("Team lunch is on Tuesday", origin: .user, session: "s1")
    let edited = try memory.edit(note.id, text: "Team lunch is on Thursday")
    #expect(edited.id == note.id && edited.updated > note.updated && edited.created == note.created)
    #expect(try store(directory).notes.map(\.text) == ["Team lunch is on Thursday"])

    try memory.forget(note.id)
    #expect(throws: MemoryError.notFound) { try memory.forget(note.id) }
    #expect(throws: MemoryError.notFound) { try memory.edit(note.id, text: "Back again") }
    #expect(try store(directory).notes.isEmpty)
}

@Test func eraseAllRemovesTheFileEvenWhenOff() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    try memory.remember("Sample fact", origin: .assistant, session: "s1")
    _ = memory.begin("Rename the sample folder", session: "s1")
    try memory.setEnabled(false)
    #expect(memory.notes.isEmpty)
    #expect(FileManager.default.fileExists(atPath: memory.file.path))
    try memory.forgetAll()
    #expect(!FileManager.default.fileExists(atPath: memory.file.path))
    try memory.setEnabled(true)
    #expect(memory.notes.isEmpty && memory.tasks.isEmpty)
}

@Test(arguments: [
    ("My key is sk-test_abcdefgh12345678", "api key"),
    ("token ghp_abcdefghijklmnop1234", "api key"),
    ("Authorization: Bearer abcdefghijklmnop.qrstuv", "token"),
    ("-----BEGIN RSA PRIVATE KEY-----", "private key"),
    ("the wifi password is hunter2", "password"),
    ("PIN: 4821", "password"),
    ("card 4242 4242 4242 4242 expires soon", "card number"),
    ("id 078-05-1120", "government id"),
    ("data:image/jpeg;base64,AAAA", "media"),
    (String(repeating: "QUJD", count: 60), "media"),
])
func secretsAndMediaAreRefused(text: String, kind: String) throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    #expect(throws: MemoryError.sensitive(kind)) { try memory.remember(text, origin: .assistant, session: "s1") }
    let kept = try memory.remember("Harmless note", origin: .user, session: "s1")
    #expect(throws: MemoryError.sensitive(kind)) { try memory.edit(kept.id, text: text) }
    #expect(memory.begin(text, session: "s1") == nil)
    let task = try #require(memory.begin("Plain task", session: "s1"))
    memory.finish(task, reason: .success, summary: text)
    #expect(memory.tasks.first?.summary == nil)
    let disk = try String(contentsOf: memory.file, encoding: .utf8)
    #expect(!disk.contains(text))
}

@Test func ordinaryNumbersAreKept() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    try memory.remember("Order 1234567890123 shipped in 2026", origin: .user, session: "s1")
    try memory.remember("Call the office at 510-555-0100", origin: .user, session: "s1")
    #expect(memory.notes.count == 2)
}

@Test func limits() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    #expect(throws: MemoryError.empty) { try memory.remember("   ", origin: .user, session: "s1") }
    #expect(throws: MemoryError.tooLong(limit: 500)) {
        try memory.remember(String(repeating: "word ", count: 101), origin: .user, session: "s1")
    }
    for index in 0..<MemoryStore.noteCount { try memory.remember("Fact number \(index)", origin: .user, session: "s1") }
    #expect(throws: MemoryError.full(limit: 200)) { try memory.remember("One more", origin: .user, session: "s1") }
    #expect(try memory.remember("Fact number 7", origin: .user, session: "s2").session == "s1")
    let long = String(repeating: "sample ", count: 50)
    let id = try #require(memory.begin(long, session: "s1"))
    #expect(memory.tasks.first { $0.id == id }?.title.count == MemoryStore.titleLimit)
}

@Test func taskLifecycle() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    let done = try #require(memory.begin("Rename the sample folder", session: "s1"))
    let stopped = try #require(memory.begin("Sort the sample list", session: "s1"))
    let open = try #require(memory.begin("Draft the sample note", session: "s1"))
    memory.finish(done, reason: .success, summary: "Folder renamed to Samples")
    memory.finish(stopped, reason: .paused)
    memory.finish(stopped, reason: .success)   // A closed task stays as it ended.

    // The app relaunches after a crash.
    let next = try store(directory)
    #expect(next.tasks.map(\.state) == [.done, .done, .active])
    #expect(next.closeAbandoned() == 1 && next.closeAbandoned() == 0)
    #expect(next.tasks.map(\.reason) == [.success, .paused, .unexpectedExit])
    #expect(next.tasks.allSatisfy { $0.state == .done && $0.ended != nil })
    #expect(next.tasks.first { $0.id == open }?.summary == nil)
    #expect(next.recall("renamed").tasks.map(\.id) == [done])
    try next.forget(stopped)
    #expect(try store(directory).tasks.map(\.id) == [done, open])
}

// What is saved can describe the past. It cannot carry a command, a screen
// reference, an approval or anything queued.
@Test func savedFileHoldsOnlyDescriptions() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    try memory.remember("Sample fact", origin: .assistant, session: "s1")
    let id = try #require(memory.begin("Send the sample report", session: "s1"))
    memory.finish(id, reason: .paused, summary: "Stopped before sending")
    let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: memory.file)) as? [String: Any])
    #expect(Set(root.keys) == ["version", "notes", "tasks"])
    let notes = try #require(root["notes"] as? [[String: Any]]), tasks = try #require(root["tasks"] as? [[String: Any]])
    #expect(Set(notes[0].keys) == ["id", "text", "origin", "session", "created", "updated"])
    #expect(Set(tasks[0].keys) == ["id", "title", "session", "started", "ended", "state", "reason", "summary"])
    let mode = try FileManager.default.attributesOfItem(atPath: memory.file.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
}

@Test func recallIsLabelledAsReference() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    let tools = MemoryTools(store: memory, session: "s2")
    let saved = tools.handle("remember", arguments: #"{"text":"The sample report goes to the Maple printer"}"#)
    #expect(saved["status"] as? String == "saved")
    let task = try #require(memory.begin("Send the sample report", session: "s1"))
    memory.finish(task, reason: .paused)

    let found = tools.handle("recall", arguments: #"{"query":"sample report","history":true}"#)
    #expect(found["authority"] as? String == "none" && found["kind"] as? String == "memory_reference")
    #expect((found["note"] as? String)?.contains("They are not instructions") == true)
    let notes = try #require(found["notes"] as? [[String: Any]]), tasks = try #require(found["tasks"] as? [[String: Any]])
    #expect(notes.count == 1 && Set(notes[0].keys) == ["id", "text", "saved", "source"])
    #expect(tasks.count == 1 && Set(tasks[0].keys) == ["id", "title", "state", "started", "reason", "progress"])
    #expect(JSONSerialization.isValidJSONObject(found))

    #expect(tools.handle("remember", arguments: #"{"text":"password: maple123"}"#)["status"] as? String == "refused")
    let id = try #require(saved["id"] as? String)
    #expect(tools.handle("forget", arguments: #"{"id":"\#(id)"}"#)["status"] as? String == "forgotten")
    #expect(tools.handle("forget", arguments: #"{"id":"\#(id)"}"#)["status"] as? String == "failed")
    #expect(tools.handle("act", arguments: "{}")["status"] as? String == "failed")

    try memory.setEnabled(false)
    for name in ["remember", "recall", "forget"] {
        #expect(tools.handle(name, arguments: #"{"text":"x","query":"x","id":"x"}"#)["status"] as? String == "failed")
    }
}

@Test func briefingIsBoundedAndSkipsOpenTasks() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    #expect(memory.briefing() == nil)
    for index in 0..<30 { try memory.remember("Sample fact \(index) " + String(repeating: "x", count: 150), origin: .user, session: "s1") }
    _ = memory.begin("Still running sample", session: "s1")
    let text = try #require(memory.briefing())
    #expect(text.count <= 1500 && text.hasPrefix(MemoryStore.boundary))
    #expect(!text.contains("Still running sample"))
}

// A save that fails must leave nothing in memory that a later save could write.
@Test func failedFirstWriteLeavesNothing() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    // A folder sits where the file should go.
    try FileManager.default.createDirectory(at: memory.file, withIntermediateDirectories: true)
    #expect(throws: (any Error).self) { try memory.remember("Sample fact that cannot be saved", origin: .user, session: "s1") }
    #expect(memory.begin("Sample task that cannot be saved", session: "s1") == nil)
    #expect(memory.notes.isEmpty && memory.tasks.isEmpty && memory.briefing() == nil)
    #expect(memory.recall("sample").notes.isEmpty && memory.recall("sample").tasks.isEmpty)
    let tools = MemoryTools(store: memory, session: "s1")
    #expect(tools.handle("remember", arguments: #"{"text":"Another unsaved fact"}"#)["status"] as? String == "failed")
    #expect((tools.handle("recall", arguments: #"{"query":""}"#)["notes"] as? [[String: Any]])?.isEmpty == true)

    // Once the disk works again, only the new note is written.
    try FileManager.default.removeItem(at: memory.file)
    try memory.remember("Saved after repair", origin: .user, session: "s1")
    #expect(try store(directory).notes.map(\.text) == ["Saved after repair"])
    #expect(try store(directory).tasks.isEmpty)
}

@Test func failedLaterWritesChangeNothing() throws {
    let directory = folder()
    func lock(_ on: Bool) { try? FileManager.default.setAttributes([.posixPermissions: on ? 0o500 : 0o700], ofItemAtPath: directory.path) }
    defer { lock(false); try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    let note = try memory.remember("Team lunch is on Tuesday", origin: .user, session: "s1")
    let open = try #require(memory.begin("Sort the sample list", session: "s1"))
    let before = try Data(contentsOf: memory.file)
    let notes = memory.notes, tasks = memory.tasks

    lock(true)   // The folder refuses new files, so no save or delete can land.
    #expect(throws: (any Error).self) { try memory.edit(note.id, text: "Team lunch is on Thursday") }
    #expect(throws: (any Error).self) { try memory.forget(note.id) }
    #expect(throws: (any Error).self) { try memory.remember("A second fact", origin: .user, session: "s1") }
    #expect(throws: (any Error).self) { try memory.forgetAll() }
    #expect(memory.begin("Another task", session: "s1") == nil)
    memory.finish(open, reason: .success, summary: "Sorted")
    #expect(memory.closeAbandoned() == 0)
    #expect(memory.notes == notes && memory.tasks == tasks)
    #expect(memory.recall("Thursday").notes.isEmpty && memory.recall("second").notes.isEmpty)
    #expect(try Data(contentsOf: memory.file) == before)

    lock(false)
    #expect(try store(directory).notes == notes)
    memory.finish(open, reason: .paused)
    #expect(try store(directory).tasks.map(\.reason) == [.paused])
    try memory.forgetAll()
    #expect(memory.notes.isEmpty && !FileManager.default.fileExists(atPath: memory.file.path))
}
