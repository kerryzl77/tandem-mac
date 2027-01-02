import Foundation
import Testing
@testable import TandemMemory

// Automatic memory (decision 0010a). Every value here is made up.

private final class Clock: @unchecked Sendable {
    var time = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(days: Double) { time += days * 86_400 }
}

private func folder() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("tandem-memory-auto-" + UUID().uuidString)
}

private func store(_ directory: URL, _ clock: Clock = Clock(), enabled: Bool = true, prefix: String = "m") throws -> MemoryStore {
    var next = 0
    return try MemoryStore(directory: directory, enabled: enabled, now: { clock.time += 1; return clock.time },
                           newID: { next += 1; return "\(prefix)\(next)" })
}

private func json(_ url: URL) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
}

private func writeJSON(_ object: Any, to url: URL) throws {
    try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted]).write(to: url)
}

// 1. Unfinished work

@Test func unfinishedWorkIsListedNewestFirstAndLabelled() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = Clock()
    let memory = try store(directory, clock)
    let done = try #require(memory.begin("Rename the sample folder", session: "s1"))
    let paused = try #require(memory.begin("Sort the sample list", session: "s1"))
    let quit = try #require(memory.begin("Draft the sample note", session: "s1"))
    let running = try #require(memory.begin("Still running sample", session: "s1"))
    memory.finish(done, reason: .success, summary: "Folder renamed")
    memory.finish(paused, reason: .paused)
    memory.finish(quit, reason: .appQuit)

    #expect(memory.unfinished(limit: 10).map(\.id) == [quit, paused])
    #expect(memory.unfinished(limit: 1).map(\.id) == [quit])
    #expect(memory.tasks.first { $0.id == done }?.finished == true)
    #expect(memory.tasks.first { $0.id == paused }?.finished == false)

    let crashed = try store(directory, clock, prefix: "c")
    #expect(crashed.closeAbandoned() == 1)
    #expect(crashed.unfinished(limit: 10).map(\.id) == [running, quit, paused])

    let text = try #require(crashed.briefing())
    let unfinishedLine = try #require(text.split(separator: "\n").first { $0.contains("Sort the sample list") })
    #expect(unfinishedLine.contains("Unfinished") && !unfinishedLine.contains("asks") && text.contains("not messages from the user"))
    let finishedLine = try #require(text.split(separator: "\n").first { $0.contains("Rename the sample folder") })
    #expect(finishedLine.hasPrefix("Finished task"))
    #expect(!text.contains("Past tasks are finished"))

    let found = MemoryTools(store: crashed, session: "s2").handle("recall", arguments: #"{"query":"sample","history":true}"#)
    let rows = try #require(found["tasks"] as? [[String: Any]])
    let progress = Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as! String, $0["progress"] as! String) })
    #expect(progress == [done: "finished", paused: "unfinished", quit: "unfinished", running: "unfinished"])

    try crashed.setEnabled(false)
    #expect(crashed.unfinished(limit: 10).isEmpty)
}

@Test func briefingKeepsUnfinishedWorkWhenNotesAreLong() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    for index in 0..<30 { try memory.remember("Sample fact \(index) " + String(repeating: "x", count: 150), origin: .user, session: "s1") }
    let paused = try #require(memory.begin("Sort the sample list", session: "s1"))
    memory.finish(paused, reason: .paused)
    let text = try #require(memory.briefing())
    #expect(text.count <= 1500 && text.hasPrefix(MemoryStore.boundary))
    #expect(text.contains("Sort the sample list"))
}

// 2. Reload and hand edits

@Test func reloadKeepsValidHandEditsAndDropsBadOnes() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    let note = try memory.remember("Team lunch is on Tuesday", origin: .user, session: "s1")
    try memory.remember("Sample fact to delete by hand", origin: .assistant, session: "s1")
    let task = try #require(memory.begin("Sort the sample list", session: "s1"))
    memory.finish(task, reason: .success)

    // The user opens memory.json in a text editor.
    var root = try json(memory.file)
    var notes = try #require(root["notes"] as? [[String: Any]])
    notes[0]["text"] = "  Team lunch is on Thursday  "
    notes[0]["command"] = "click send"                      // Unknown keys are dropped.
    notes.remove(at: 1)
    notes.append(["id": "h1", "text": "the wifi password is hunter2", "origin": "user", "session": "s1",
                  "created": "2027-01-15T08:00:00Z", "updated": "2027-01-15T08:00:00Z"])
    notes.append(["id": "h2", "text": String(repeating: "long ", count: 120), "origin": "user", "session": "s1",
                  "created": "2027-01-15T08:00:00Z", "updated": "2027-01-15T08:00:00Z"])
    notes.append(["id": "h3", "text": "No dates here"])
    notes.append(["id": "h4", "text": "Hand-written fact", "origin": "user", "session": "hand",
                  "created": "2027-01-15T08:00:00Z", "updated": "2027-01-15T08:00:00Z"])
    root["notes"] = (notes as [Any]) + ["not an object"]
    var tasks = try #require(root["tasks"] as? [[String: Any]])
    tasks.append(["id": "h5", "title": "Pay with card 4242 4242 4242 4242", "session": "s1",
                  "started": "2027-01-15T08:00:00Z", "state": "done", "reason": "paused"])
    root["tasks"] = tasks
    root["approval"] = "yes"
    try writeJSON(root, to: memory.file)

    let report = try memory.reload()
    #expect(report.dropped == 5 && report.expired == 0 && report.setAside == nil)
    #expect(memory.notes.map(\.text) == ["Team lunch is on Thursday", "Hand-written fact"])
    #expect(memory.notes.first?.id == note.id)
    #expect(memory.tasks.map(\.id) == [task])
    #expect(memory.lastLoad == report)

    // The cleaned file is written back. Only the known keys remain.
    let cleaned = try json(memory.file)
    #expect(Set(cleaned.keys) == ["version", "notes", "tasks"])
    #expect(try #require(cleaned["notes"] as? [[String: Any]]).allSatisfy { $0["command"] == nil })
    let disk = try String(contentsOf: memory.file, encoding: .utf8)
    #expect(!disk.contains("hunter2") && !disk.contains("4242"))
    let mode = try FileManager.default.attributesOfItem(atPath: memory.file.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    #expect(try store(directory).notes.map(\.text) == ["Team lunch is on Thursday", "Hand-written fact"])
    #expect(try memory.reload() == MemoryStore.LoadReport())
}

@Test func invalidFileIsSetAsideAndNothingIsLost() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    try memory.remember("Sample fact", origin: .user, session: "s1")
    let broken = Data(#"{"version":1,"notes":[{"id":"m1","text":"Sample fact" "#.utf8)
    try broken.write(to: memory.file)

    let report = try memory.reload()
    let aside = directory.appendingPathComponent("memory.json.invalid")
    #expect(report.setAside == aside)
    #expect(try Data(contentsOf: aside) == broken)
    #expect(memory.notes.isEmpty && memory.tasks.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: memory.file.path))

    // A fresh launch on a broken file also sets it aside and starts empty.
    try broken.write(to: memory.file)
    let relaunch = try store(directory)
    #expect(relaunch.lastLoad.setAside == aside && relaunch.notes.isEmpty)
    try relaunch.remember("New fact", origin: .user, session: "s2")
    #expect(try store(directory).notes.map(\.text) == ["New fact"])

    // Erase also removes the copy kept aside.
    try relaunch.forgetAll()
    #expect(!FileManager.default.fileExists(atPath: aside.path))
}

@Test func reloadWhileOffReadsNothing() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    try store(directory).remember("Sample fact", origin: .user, session: "s1")
    let memory = try store(directory, enabled: false)
    #expect(throws: MemoryError.disabled) { try memory.reload() }
    #expect(memory.notes.isEmpty && memory.readable() == MemoryStore.offText)
}

// A save made before the app reloads keeps the user's hand edit.
@Test func saveAfterHandEditKeepsTheEdit() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    try memory.remember("Team lunch is on Tuesday", origin: .user, session: "s1")
    var root = try json(memory.file)
    var notes = try #require(root["notes"] as? [[String: Any]])
    notes[0]["text"] = "Team lunch is on Thursday"
    root["notes"] = notes
    try writeJSON(root, to: memory.file)

    try memory.remember("Second fact", origin: .user, session: "s1")
    #expect(memory.notes.map(\.text) == ["Team lunch is on Thursday", "Second fact"])
    #expect(try store(directory).notes.map(\.text) == ["Team lunch is on Thursday", "Second fact"])
}

// A reload whose cleaned file cannot be written changes nothing in memory.
@Test func failedReloadWriteChangesNothing() throws {
    let directory = folder()
    func lock(_ on: Bool) { try? FileManager.default.setAttributes([.posixPermissions: on ? 0o500 : 0o700], ofItemAtPath: directory.path) }
    defer { lock(false); try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    try memory.remember("Sample fact", origin: .user, session: "s1")
    let before = memory.notes
    var root = try json(memory.file)
    var notes = try #require(root["notes"] as? [[String: Any]])
    notes.append(["id": "h1", "text": "PIN: 4821", "origin": "user", "session": "s1",
                  "created": "2027-01-15T08:00:00Z", "updated": "2027-01-15T08:00:00Z"])
    root["notes"] = notes
    try writeJSON(root, to: memory.file)
    lock(true)
    #expect(throws: (any Error).self) { try memory.reload() }
    #expect(memory.notes == before)
    #expect(throws: (any Error).self) { try memory.remember("Another fact", origin: .user, session: "s1") }
    #expect(memory.notes == before)
    lock(false)
    #expect(try memory.reload().dropped == 1)
    #expect(memory.notes == before)
}

// 3. Edit by voice

@Test func reviseToolEditsThroughTheSameChecks() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    let tools = MemoryTools(store: memory, session: "s1")
    #expect(MemoryTools.names == ["remember", "recall", "forget", "revise"])
    let saved = tools.handle("remember", arguments: #"{"text":"Team lunch is on Tuesday"}"#)
    let id = try #require(saved["id"] as? String)

    let revised = tools.handle("revise", arguments: #"{"id":"\#(id)","text":"Team lunch is on Thursday"}"#)
    #expect(revised["status"] as? String == "revised" && revised["id"] as? String == id)
    #expect(try store(directory).notes.map(\.text) == ["Team lunch is on Thursday"])

    #expect(tools.handle("revise", arguments: #"{"id":"\#(id)","text":"password: maple123"}"#)["status"] as? String == "refused")
    #expect(tools.handle("revise", arguments: #"{"id":"\#(id)","text":"   "}"#)["status"] as? String == "failed")
    #expect(tools.handle("revise", arguments: #"{"id":"nope","text":"Fine text"}"#)["status"] as? String == "failed")
    #expect(memory.notes.map(\.text) == ["Team lunch is on Thursday"])

    try memory.setEnabled(false)
    #expect(tools.handle("revise", arguments: #"{"id":"\#(id)","text":"Off now"}"#)["status"] as? String == "failed")
}

// 4. Retention

@Test func oldTaskEntriesExpireAndNotesStay() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = Clock()
    let memory = try store(directory, clock)
    try memory.remember("Old but kept note", origin: .user, session: "s1")
    let old = try #require(memory.begin("Old finished sample", session: "s1"))
    memory.finish(old, reason: .success)
    let oldPaused = try #require(memory.begin("Old paused sample", session: "s1"))
    memory.finish(oldPaused, reason: .paused)
    clock.advance(days: 20)
    let recent = try #require(memory.begin("Recent paused sample", session: "s1"))
    memory.finish(recent, reason: .paused)

    clock.advance(days: 11)   // The first two are now more than 30 days old.
    let report = try memory.reload()
    #expect(report.expired == 2 && report.dropped == 0)
    #expect(memory.tasks.map(\.id) == [recent] && memory.notes.count == 1)
    #expect(try store(directory, clock, prefix: "x").tasks.map(\.id) == [recent])

    clock.advance(days: 30)
    let relaunch = try store(directory, clock, prefix: "y")
    #expect(relaunch.tasks.isEmpty && relaunch.lastLoad.expired == 1)
    #expect(relaunch.notes.map(\.text) == ["Old but kept note"])
}

// 5. Who saved each note

@Test func notesShowWhoSavedThem() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    try memory.remember("The user said this", origin: .user, session: "s1")
    let tools = MemoryTools(store: memory, session: "s1")
    let saved = tools.handle("remember", arguments: #"{"text":"Tandem noticed this"}"#)
    #expect(saved["source"] as? String == "assistant")
    let found = tools.handle("recall", arguments: #"{"query":""}"#)
    let rows = try #require(found["notes"] as? [[String: Any]])
    let source = Dictionary(uniqueKeysWithValues: rows.map { ($0["text"] as! String, $0["source"] as! String) })
    #expect(source == ["The user said this": "user", "Tandem noticed this": "assistant"])
}

// 6. Plain-text view

@Test func readableListsEverythingWithIdsAndTheBoundary() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    #expect(memory.readable().contains("nothing"))
    #expect(memory.readable().contains(MemoryStore.readableBoundary))
    let mine = try memory.remember("The test printer is called Maple", origin: .user, session: "s1")
    let auto = try memory.remember("Prefers short replies", origin: .assistant, session: "s1")
    let done = try #require(memory.begin("Rename the sample folder", session: "s1"))
    memory.finish(done, reason: .success, summary: "Folder renamed to Samples")
    let paused = try #require(memory.begin("Sort the sample list", session: "s1"))
    memory.finish(paused, reason: .paused)

    let text = memory.readable()
    #expect(text.contains(MemoryStore.readableBoundary))
    for id in [mine.id, auto.id, done, paused] { #expect(text.contains("[\(id)]")) }
    let lines = text.split(separator: "\n")
    #expect(lines.contains { $0.contains(mine.id) && $0.contains("saved by you") })
    #expect(lines.contains { $0.contains(auto.id) && $0.contains("saved by Tandem") })
    #expect(lines.contains { $0.contains(done) && $0.contains("Folder renamed to Samples") })
    let unfinishedHeader = try #require(lines.firstIndex { $0.hasPrefix("Unfinished") })
    let pausedLine = try #require(lines.firstIndex { $0.contains(paused) })
    let finishedHeader = try #require(lines.firstIndex { $0.hasPrefix("Finished") })
    #expect(unfinishedHeader < pausedLine && pausedLine < finishedHeader)

    for index in 0..<50 { try memory.remember("Sample fact \(index) " + String(repeating: "plain words ", count: 30), origin: .user, session: "s1") }
    let bounded = memory.readable(limit: 2000)
    #expect(bounded.count <= 2000 && bounded.contains(MemoryStore.readableBoundary) && bounded.contains("more"))
}

// A note the user asked for is labelled as theirs. One the model chose to save is labelled as the assistant's.
@Test func rememberLabelsWhoAskedForTheNote() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-label-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true)
    let tools = MemoryTools(store:store,session:"s")
    #expect(tools.handle("remember",arguments:#"{"text":"The sample worksheet color is Violet","asked":true}"#)["source"] as? String == "user")
    #expect(tools.handle("remember",arguments:#"{"text":"The sample printer is Maple"}"#)["source"] as? String == "assistant")
    #expect(tools.handle("remember",arguments:#"{"text":"The sample desk is Oak","asked":false}"#)["source"] as? String == "assistant")
    #expect(store.notes.map(\.origin.rawValue).sorted() == ["assistant","assistant","user"])
}

@Test func summaryChecksSensitiveTextBeforeShortening() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    let prefix = String(repeating:"word ", count:99)
    let id = try #require(memory.begin("Read sample", session:"s1"))
    memory.finish(id, reason:.success, summary:prefix + "sk-demo12345678")
    #expect(memory.tasks.first?.finished == true)
    #expect(memory.tasks.first?.summary == nil)
    let disk = try String(contentsOf:memory.file, encoding:.utf8)
    #expect(!disk.contains("sk-de"))
    let other = try #require(memory.begin("Read next sample", session:"s1"))
    memory.finish(other, reason:.success, summary:prefix + "words remaining")
    #expect(memory.tasks.last?.summary == prefix + "words")
}

@Test func distinctInvalidEditsAreBothRecoverableAndErasable() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    try memory.remember("Sample fact", origin:.user, session:"s1")
    let first = Data("{ first edit".utf8), second = Data("{ second edit".utf8)
    try first.write(to:memory.file)
    let one = try #require(try memory.reload().setAside)
    try second.write(to:memory.file)
    let next = try store(directory)
    let two = try #require(next.lastLoad.setAside)
    #expect(one != two)
    #expect(try Data(contentsOf:one) == first)
    #expect(try Data(contentsOf:two) == second)
    let unrelated = one.appendingPathExtension("notes")
    try first.write(to:unrelated)
    try next.setEnabled(false)
    try next.forgetAll()
    #expect(!FileManager.default.fileExists(atPath:one.path))
    #expect(!FileManager.default.fileExists(atPath:two.path))
    #expect(try Data(contentsOf:unrelated) == first)
}

@Test func retitleChangesOnlyAnOpenEntry() throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    func retitle(_ id: String,_ goal: String) throws {
        try memory.track(id,goal:goal,sendTo:nil,progress:nil,beforeChange:false,condition:nil,remaining:nil,watchBeforeChange:false,record:nil)
    }
    let task = try #require(memory.begin("Sort the sample list", session: "s1"))
    try retitle(task, "Sort the sample list by date")
    #expect(try store(directory).tasks.map(\.title) == ["Sort the sample list by date"])
    #expect(throws: MemoryError.self) { try retitle(task, "the password is hunter2") }
    #expect(throws: MemoryError.notFound) { try retitle("missing", "Other") }
    memory.finish(task, reason: .cancelled)
    #expect(throws: MemoryError.notFound) { try retitle(task, "Other") }
    #expect(memory.tasks.map(\.title) == ["Sort the sample list by date"])
    #expect(memory.unfinished().isEmpty && memory.briefing() == nil)
    #expect(memory.readable().contains("(cancelled, not done)"))
}

@Test(arguments: ["forget", "revise"])
func changingOneNoteDisclosesPossibleCopiesInHistory(operation: String) throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    let note = try memory.remember("Worksheet color is Violet.", origin: .user, session: "s1")
    let task = try #require(memory.begin("Print violet labels", session: "s1"))
    memory.finish(task, reason: .success)
    let unrelated = try #require(memory.begin("Find violets", session: "s1"))
    memory.finish(unrelated, reason: .success)
    let tools = MemoryTools(store: memory, session: "s2")
    let args = operation == "forget" ? #"{"id":"\#(note.id)"}"# : #"{"id":"\#(note.id)","text":"Worksheet color is Teal."}"#
    let result = tools.handle(operation, arguments: args)
    #expect(result["id"] as? String == note.id)
    #expect(result["scope"] as? String == "one_entry")
    #expect(result["shared_word_ids"] as? [String] == [task])
    #expect(try store(directory).briefing()?.contains("Print violet labels") == true)

    let removed = tools.handle("forget", arguments: #"{"id":"\#(task)"}"#)
    #expect(removed["id"] as? String == task)
    #expect(removed["scope"] as? String == "one_entry")
    let reopened = try store(directory)
    #expect(reopened.tasks.map(\.id) == [unrelated])
    #expect(reopened.notes.map(\.text) == (operation == "forget" ? [] : ["Worksheet color is Teal."]))
}


// The hint must name the entry that repeats the fact: when common words are shared with many
// other notes, when the language has no spaces, and when there are more copies than fit.
@Test(arguments: ["common", "chinese", "japanese", "many"])
func hintsFindTheCopyOfAForgottenFact(kind: String) throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = try store(directory)
    let fact = ["common": "The worksheet color is Violet", "chinese": "我的工作表颜色是紫色",
                "japanese": "ワークシートの色は紫色です", "many": "Violet"][kind]!
    let note = try memory.remember(fact, origin: .user, session: "s1")
    if kind == "common" {
        for room in 1...9 { try memory.remember("The printer in room \(room) is the color laser", origin: .user, session: "s1") }
    }
    let titles = ["common": ["Print violet labels"], "chinese": ["把工作表填成紫色", "打印标签"],
                  "japanese": ["紫色のラベルを印刷する", "メールを読む"], "many": (1...12).map { "Violet job \($0)" }][kind]!
    var ids = [String]()
    for title in titles {
        let id = try #require(memory.begin(title, session: "s1"))
        memory.finish(id, reason: .success)
        ids.append(id)
    }
    let result = MemoryTools(store: memory, session: "s2").handle("forget", arguments: #"{"id":"\#(note.id)"}"#)
    let hints = try #require(result["shared_word_ids"] as? [String])
    #expect(result["status"] as? String == "forgotten" && result["scope"] as? String == "one_entry")
    if kind == "many" {
        #expect(hints == Array(ids.prefix(8)) && result["shared_word_more"] as? Int == 4)
        #expect((result["note"] as? String)?.contains("shared_word_more further entries") == true)
    } else {
        // Nine other notes share "the", "is" and "color". The copy still comes first.
        #expect(hints.first == ids[0] && result["shared_word_more"] as? Int == (kind == "common" ? 2 : nil))
        if kind != "common" { #expect(hints == [ids[0]]) }
    }
    #expect((result["note"] as? String)?.contains("Only this entry changed") == true)
    // Nothing else was removed.
    #expect(try store(directory).tasks.count == titles.count)
}
