import Foundation
import Testing
@testable import TandemMemory

private func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("tandem-resume-" + UUID().uuidString) }
private let long = String(repeating:"Watch the sample build and read every line of its log. ",count:20) + "Send the result to Claude Code.\n"

private func track(_ store: MemoryStore,_ id: String,goal: String = long,progress: String? = nil,before: Bool = false,
                   condition: String? = nil,remaining: TimeInterval? = nil) {
    try? store.track(id,goal:goal,sendTo:nil,progress:progress,beforeChange:before,condition:condition,remaining:remaining,watchBeforeChange:false,record:nil)
}

// The goal, progress and condition have no length limit and come back exactly as written. The title stays short.
@Test func aTaskComesBackExactlyAsWritten() throws {
    let folder = folder()
    defer { try? FileManager.default.removeItem(at:folder) }
    var time = Date(timeIntervalSince1970:1_800_000_000)
    let store = try MemoryStore(directory:folder,enabled:true,now:{ time })
    let id = try #require(store.begin(long,session:"s1"))
    track(store,id,progress:"  " + long,condition:long + "passes",remaining:3600)
    time += 600
    track(store,id,progress:"  " + long,condition:long + "passes",remaining:3000.4)      // Measured again: the same limit.
    let next = try MemoryStore(directory:folder,enabled:true,now:{ time })
    #expect(next.lastLoad == MemoryStore.LoadReport() && next.closeAbandoned() == 1)
    let task = try #require(next.tasks.first)
    #expect(task.goal == long && task.progress == "  " + long && task.condition == long + "passes" && task.title.count == MemoryStore.titleLimit)
    #expect(task.deadline == Date(timeIntervalSince1970:1_800_003_600))
    func row() throws -> [String:Any] {
        let found = MemoryTools(store:next,session:"s2").handle("recall",arguments:#"{"query":"result claude passes","history":true}"#)
        return try #require((found["tasks"] as? [[String:Any]])?.first)
    }
    let first = try row()
    #expect(first["goal"] as? String == long && first["latest_progress"] as? String == "  " + long && first["condition"] as? String == long + "passes")
    #expect(first["deadline"] as? String == "2027-01-15T09:00:00Z" && first["deadline_in_seconds"] as? Int == 3000 && first["deadline_passed"] as? Bool == false)
    #expect(first["summary"] == nil && first["progress"] as? String == "unfinished")
    time += 3000
    #expect(try row()["deadline_passed"] as? Bool == true && row()["deadline_in_seconds"] as? Int == 0)
    track(next,id,goal:"Other")          // It has ended.
    #expect(next.tasks.first?.goal == long)
}

// Whether a limit has passed follows from the time itself. The whole seconds left read 0 for the last part of a second before it.
@Test(arguments:[(-1.0,1,false),(-0.9,0,false),(-0.001,0,false),(0,0,true),(0.001,0,true),(5,0,true)])
func aLimitHasPassedOnlyOnceItsTimeIsReached(after: Double,left: Int,passed: Bool) throws {
    let folder = folder()
    defer { try? FileManager.default.removeItem(at:folder) }
    var time = Date(timeIntervalSince1970:1_800_000_000)
    let store = try MemoryStore(directory:folder,enabled:true,now:{ time })
    let id = try #require(store.begin("Watch the build",session:"s1"))
    track(store,id,goal:"Watch the build",condition:"READY",remaining:60)
    time += 60 + after
    let found = MemoryTools(store:store,session:"s2").handle("recall",arguments:#"{"query":"build","history":true}"#)
    let row = try #require((found["tasks"] as? [[String:Any]])?.first)
    #expect(row["deadline_in_seconds"] as? Int == left && row["deadline_passed"] as? Bool == passed,"\(row)")
}

// The record beside a note can be edited in the file like the note itself. What the user wrote there is told as it stands,
// however long it is. A secret there never reaches the model, and the note stays.
@Test(arguments:["own","long","secret"]) func aNotesRecordEditedByHand(kind: String) throws {
    let folder = folder()
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), own = "Tandem's record: the card expired."
    try store.remember("The report went out",origin:.assistant,session:"s1",record:own)
    let edited = kind == "own" ? "My own words" : kind == "long" ? String(repeating:"My own words. ",count:60) + "End" : "The password is hunter2"
    try Data(String(contentsOf:store.file,encoding:.utf8).replacingOccurrences(of:own,with:edited).utf8).write(to:store.file)
    let found = MemoryTools(store:store,session:"s2").handle("recall",arguments:#"{"query":"report"}"#)
    let row = try #require((found["notes"] as? [[String:Any]])?.first), told = kind == "secret" ? nil : edited
    #expect(row["text"] as? String == "The report went out" && row["tandem_record"] as? String == told,"\(row)")
    #expect(store.briefing()?.contains("Note: The report went out (written by the assistant)" + (told.map { " " + $0 } ?? "")) == true)
    #expect(store.briefing()?.contains("hunter2") == false)
    if kind == "secret" {
        #expect(try store.reload().dropped == 0 && store.notes.count == 1)
        #expect(try !String(contentsOf:store.file,encoding:.utf8).contains("hunter2"))
    }
}

// A file from an older version opens as before, and an entry from it has only what it was saved with.
@Test func anOlderFileStillOpens() throws {
    let folder = folder()
    defer { try? FileManager.default.removeItem(at:folder) }
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    let file = #"{"version":1,"notes":[],"tasks":[{"id":"a","title":"Watch the page","session":"s","started":"2027-01-15T08:00:00Z","ended":"2027-01-15T08:10:00Z","state":"done","reason":"paused","summary":"Was waiting for: READY"}]}"#
    try Data(file.utf8).write(to:folder.appendingPathComponent("memory.json"))
    let store = try MemoryStore(directory:folder,enabled:true,now:{ Date(timeIntervalSince1970:1_800_010_000) })
    let task = try #require(store.tasks.first)
    #expect(store.lastLoad.dropped == 0 && task.summary == "Was waiting for: READY" && task.interrupted)
    #expect(task.goal == nil && task.progress == nil && task.condition == nil && task.deadline == nil)
}

// A secret never reaches the disk, wherever in the text it stands. An older note is not kept in its place.
@Test(arguments:["progress","condition","hand edit"]) func aSecretInATaskIsLeftOut(place: String) throws {
    let folder = folder()
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), secret = long + "The password is hunter2"
    let id = try #require(store.begin(long,session:"s1"))
    track(store,id,progress:"Step one",condition:"READY")
    if place == "hand edit" {
        let text = try String(contentsOf:store.file,encoding:.utf8).replacingOccurrences(of:"Step one",with:"The password is hunter2")
        try Data(text.utf8).write(to:store.file)
        #expect(try store.reload().dropped == 1 && store.tasks.isEmpty)
    } else {
        track(store,id,progress:place == "progress" ? secret : "Step two",condition:place == "condition" ? secret : "READY")
        #expect(store.tasks.first?.progress == (place == "progress" ? nil : "Step two") && store.tasks.first?.condition == (place == "condition" ? nil : "READY"))
    }
    #expect(try !String(contentsOf:store.file,encoding:.utf8).contains("hunter2"))
}

// A corrected goal, its title, destination and progress go to the disk in one save. The file is read here while that
// save is being made: it is still the old task in every part.
@Test func aCorrectedGoalIsOneSave() throws {
    let folder = folder()
    defer { try? FileManager.default.removeItem(at:folder) }
    var during: (() -> Void)?, seen = [[String?]]()
    let store = try MemoryStore(directory:folder,enabled:true,now:{ during?(); return Date(timeIntervalSince1970:1_800_000_000) })
    let id = try #require(store.begin("Tell Codex",session:"s1"))
    func parts() throws -> [String?] {
        let task = try #require(try MemoryStore(directory:folder,enabled:true,now:{ Date(timeIntervalSince1970:1_800_000_000) }).tasks.first)
        return [task.title,task.goal,task.sendTo,task.progress]
    }
    try store.track(id,goal:"Tell Codex",sendTo:"Codex",progress:"One left",beforeChange:false,condition:"READY",remaining:60,watchBeforeChange:false,record:nil)
    during = { if let now = try? parts() { seen.append(now) } }
    try store.track(id,goal:"Tell Claude Code",sendTo:"Claude Code",progress:"One left",beforeChange:true,condition:"READY",remaining:60,watchBeforeChange:true,record:nil)
    #expect(!seen.isEmpty && seen.allSatisfy { $0 == ["Tell Codex","Tell Codex","Codex","One left"] },"\(seen)")
    #expect(try parts() == ["Tell Claude Code","Tell Claude Code","Claude Code","One left"])
}
