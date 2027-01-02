#if DEBUG
import AppKit
import ApplicationServices
import CryptoKit

/// Rehearsal only. Limits one debug run to the listed windows of a few local
/// processes that were running before Tandem started. It can only refuse. It never
/// approves, relabels, reorders or retries an action. A release build has none of it.
@MainActor package final class Confinement {
    /// Written to the session log. check-release.zsh rejects a build that contains it.
    package nonisolated static let marker = "tandem-rehearsal-confinement"
    package nonisolated static let argument = "--confine"
    nonisolated static let bundlePrefix = "local.tandem.mock."

    package enum Refusal: Error, Equatable, CustomStringConvertible {
        case configuration(String)  // The list is unusable. No session can start.
        case stale(String)          // A listed process ended or changed. Permanent for this run.
        case outside(String)        // Something else would receive the input. Can pass.
        case command(String)        // This key, click or text is never allowed.
        case launch(String)         // open_app. Nothing was opened.

        package var description: String {
            switch self {
            case .configuration(let why): "Rehearsal list refused: " + why
            case .stale(let why): "Rehearsal ended: " + why + " No more screen images or input. Quit Tandem and make a new list."
            case .outside(let why), .command(let why), .launch(let why): why
            }
        }
        package var passes: Bool {
            if case .outside = self { true } else { false }
        }
    }

    /// One process exactly as the local list names it.
    package struct Pin: Equatable, Sendable, Decodable {
        package let pid: pid_t
        package let started: Int64          // Microseconds since 1970, from the kernel.
        package let bundleID: String
        package let executable: String      // Resolved path.
        package let sha256: String
        package let windows: [UInt32]
        /// Off unless the list says so. See `helper`.
        package let webHelpers: Bool

        package init(pid: pid_t, started: Int64, bundleID: String, executable: String, sha256: String, windows: [UInt32],
                     webHelpers: Bool = false) {
            self.pid = pid
            self.started = started
            self.bundleID = bundleID
            self.executable = executable
            self.sha256 = sha256
            self.windows = windows
            self.webHelpers = webHelpers
        }
        private enum Key: String, CodingKey {
            case pid, started = "start_time", second = "start_sec", micro = "start_usec", bundleID = "bundle_id", executable, sha256, windows, webHelpers = "web_helpers"
        }
        private struct Numbered: Decodable { let number: UInt32 }
        package init(from decoder: Decoder) throws {
            let row = try decoder.container(keyedBy:Key.self)
            pid = try row.decode(pid_t.self,forKey:.pid)
            started = try Self.microseconds(row)
            bundleID = try row.decode(String.self,forKey:.bundleID)
            executable = try row.decode(String.self,forKey:.executable)
            sha256 = try row.decode(String.self,forKey:.sha256).lowercased()
            webHelpers = try row.decodeIfPresent(Bool.self,forKey:.webHelpers) ?? false
            if let numbers = try? row.decode([UInt32].self,forKey:.windows) { windows = numbers }
            else { windows = try row.decode([Numbered].self,forKey:.windows).map(\.number) }
        }
        // Seconds since 1970: exact whole parts, "seconds.microseconds" text, or a JSON number.
        private static func microseconds(_ row: KeyedDecodingContainer<Key>) throws -> Int64 {
            func bad() -> Error {
                DecodingError.dataCorruptedError(forKey:.started,in:row,debugDescription:"not seconds with microseconds")
            }
            if row.contains(.second) || row.contains(.micro) {
                let whole = try row.decode(Int64.self,forKey:.second), part = try row.decode(Int64.self,forKey:.micro)
                guard (1..<10_000_000_000).contains(whole), (0..<1_000_000).contains(part) else { throw bad() }
                return whole * 1_000_000 + part
            }
            if let seconds = try? row.decode(Double.self,forKey:.started) {
                guard seconds.isFinite, seconds > 0, seconds < 1e10 else { throw bad() }
                return Int64((seconds * 1_000_000).rounded())
            }
            let parts = try row.decode(String.self,forKey:.started).split(separator:".",omittingEmptySubsequences:false)
            guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  parts[0].count <= 10, parts[1].count == 6, let whole = Int64(parts[0]), let part = Int64(parts[1])
            else { throw bad() }
            return whole * 1_000_000 + part
        }
    }

    // MARK: The machine, replaced as a whole in tests

    package struct Stamp: Equatable, Sendable {
        package var file: UInt64, size: Int64, modified: Int64, changed: Int64
        package init(file: UInt64, size: Int64, modified: Int64, changed: Int64) {
            self.file = file; self.size = size; self.modified = modified; self.changed = changed
        }
    }
    package struct Running: Equatable, Sendable {
        package var started: Int64, bundleID: String?, executable: String, stamp: Stamp
        package init(started: Int64, bundleID: String?, executable: String, stamp: Stamp) {
            self.started = started; self.bundleID = bundleID; self.executable = executable; self.stamp = stamp
        }
    }
    package struct Surface: Equatable, Sendable {
        package var number: UInt32, pid: pid_t, layer: Int, bounds: CGRect
        package init(number: UInt32, pid: pid_t, layer: Int = 0, bounds: CGRect = .zero) {
            self.number = number; self.pid = pid; self.layer = layer; self.bounds = bounds
        }
    }
    /// What a press at a point would reach: the window server's window and the accessibility element.
    package struct Hit: Equatable, Sendable {
        package var window: UInt32, windowPID: pid_t, elementPID: pid_t?, role: String, subrole: String
        package init(window: UInt32, windowPID: pid_t, elementPID: pid_t?, role: String = "", subrole: String = "") {
            self.window = window; self.windowPID = windowPID; self.elementPID = elementPID
            self.role = role; self.subrole = subrole
        }
    }
    /// The process that owns the focused element, and the window that has the keyboard if it can be read.
    package struct Focus: Equatable, Sendable {
        package var pid: pid_t, window: UInt32?
        package init(pid: pid_t, window: UInt32?) { self.pid = pid; self.window = window }
    }
    /// A lookup that gave no answer. It ends the run like a difference, with its own cause.
    package struct Unread: Error {
        package let cause: GuardCause
        package init(_ cause: GuardCause) { self.cause = cause }
    }
    @MainActor package protocol Machine: AnyObject {
        func running(_ pid: pid_t) throws -> Running?      // Nil once it has exited. Throws Unread without an answer.
        func digest(_ path: String) -> String?
        func name(_ pid: pid_t) -> String?
        func front() -> pid_t?
        func keyboard() -> Focus?
        func hit(_ point: CGPoint) -> Hit?
        func pointer() -> CGPoint
        func onScreen() throws -> [Surface]                // Throws Unread without an answer.
        func isWebHelper(_ pid: pid_t, of owner: pid_t) -> Bool
    }

    private let machine: any Machine
    package let pins: [Pin]
    private let names: [pid_t: String]
    private var stamps: [pid_t: Stamp]
    private let owners: [UInt32: pid_t]             // Listed window to listed process.
    package private(set) var ended: Refusal?
    /// Called once when a check here fails.
    package var onEnd: (() -> Void)?
    /// Why a check here ended the run. The first one stays.
    package private(set) var loss: GuardLoss?
    /// For the result file: list checks, app lookups that gave no bundle ID, and when the last check passed.
    package private(set) var checks = 0, bundleMisses = 0, lastGood = ContinuousClock.now

    /// Checks the whole list against the live processes. Throws unless every entry matches.
    package init(_ pins: [Pin], machine: any Machine) throws {
        try Self.check(pins)
        self.machine = machine
        self.pins = pins
        var names = [pid_t: String](), stamps = [pid_t: Stamp](), owners = [UInt32: pid_t]()
        for pin in pins {
            guard let live = try? machine.running(pin.pid) else { throw Refusal.configuration("process \(pin.pid) is not running.") }
            guard live.started == pin.started else { throw Refusal.configuration("process \(pin.pid) has another start time.") }
            guard live.bundleID == pin.bundleID, live.executable == pin.executable else {
                throw Refusal.configuration("process \(pin.pid) is a different app.")
            }
            // A file written after the process started is not the program that is running.
            guard live.stamp.modified <= live.started, machine.digest(pin.executable) == pin.sha256 else {
                throw Refusal.configuration("the program file of process \(pin.pid) is not the listed one.")
            }
            names[pin.pid] = machine.name(pin.pid) ?? pin.bundleID
            stamps[pin.pid] = live.stamp
            for number in pin.windows { owners[number] = pin.pid }
        }
        self.names = names
        self.stamps = stamps
        self.owners = owners
        guard let shown = try? machine.onScreen() else { throw Refusal.configuration("the windows cannot be read.") }
        for (number,pid) in owners where !shown.contains(where:{ $0.number == number && $0.pid == pid }) {
            throw Refusal.configuration("window \(number) of \(names[pid] ?? "") is not on screen.")
        }
        for pin in pins where unlisted(pin.pid,shown) {
            throw Refusal.configuration("\(names[pin.pid] ?? "") has a window the list does not name.")
        }
    }

    private static func check(_ pins: [Pin]) throws {
        guard (1...5).contains(pins.count) else { throw Refusal.configuration("expected one to five processes.") }
        let windows = pins.flatMap(\.windows)
        guard Set(pins.map(\.pid)).count == pins.count, Set(pins.map(\.bundleID)).count == pins.count,
              Set(windows).count == windows.count else { throw Refusal.configuration("a process or window is listed twice.") }
        for pin in pins {
            let practice = pin.bundleID.hasPrefix(bundlePrefix)
            guard practice, pin.pid > 1, pin.pid != getpid(), pin.started > 0, pin.executable.hasPrefix("/"), pin.sha256.utf8.count == 64,
                  pin.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  !pin.windows.isEmpty, !pin.windows.contains(0)
            else { throw Refusal.configuration("the entry for process \(pin.pid) is incomplete or not a practice app.") }
        }
    }

    package static func read(_ data: Data, machine: any Machine) throws -> Confinement {
        struct List: Decodable { let processes: [Pin] }
        guard data.count <= 65_536 else { throw Refusal.configuration("the file is too large.") }
        let list: List
        do { list = try JSONDecoder().decode(List.self,from:data) }
        catch { throw Refusal.configuration("the file is not a valid process list.") }
        return try Confinement(list.processes,machine:machine)
    }

    /// Nil when this launch did not ask for confinement. Any use of the argument other than
    /// exactly `--confine /absolute/path.json` is an error, so a typing slip cannot run open.
    package static func requested(_ arguments: [String]) throws -> URL? {
        guard arguments.dropFirst().contains(where:{ $0.lowercased().contains("confin") }) else { return nil }
        guard arguments.count == 3, arguments[1] == argument, arguments[2].hasPrefix("/") else {
            throw Refusal.configuration("expected only --confine and one absolute path.")
        }
        return URL(fileURLWithPath:arguments[2])
    }

    package var title: String { pins.compactMap { names[$0.pid] }.formatted(.list(type:.and).locale(Locale(identifier:"en_US"))) }
    package var summary: [String:Any] {
        ["type":Self.marker,"confined":true,"tandem_pid":Int(getpid()),
         "processes":pins.map { ["pid":Int($0.pid),"start_us":$0.started,"bundle_id":$0.bundleID,
                                 "sha256":$0.sha256,"windows":$0.windows.map(Int.init)] as [String:Any] }]
    }

    // MARK: Identity

    /// Throws from the first mismatch until Tandem quits.
    package func verify() throws {
        if let ended { throw ended }
        checks += 1
        for (index,pin) in pins.enumerated() {
            let name = names[pin.pid] ?? ""
            let found: Running?
            do { found = try machine.running(pin.pid) }
            catch { throw end("\(name) cannot be checked.",(error as? Unread)?.cause ?? .listProcessUnreadable,index) }
            guard let live = found else { throw end("\(name) is no longer running.",.listProcessGone,index) }
            guard live.started == pin.started else { throw end("another process now has the number of \(name).",.listProcessReplaced,index) }
            guard live.executable == pin.executable else { throw end("the process of \(name) is now a different app.",.listPathChanged,index) }
            if live.stamp != stamps[pin.pid] {
                let digest = machine.digest(pin.executable)
                guard digest == pin.sha256 else {
                    throw end("the program file of \(name) changed.",digest == nil ? .listDigestUnreadable : .listFileChanged,index)
                }
                stamps[pin.pid] = live.stamp
            }
            // macOS sometimes has no app record for a moment while the app runs on. The kernel's start time, the
            // path and the program file above already say it is the same program, so only another ID is a change.
            if live.bundleID == nil { bundleMisses += 1 }
            else if live.bundleID != pin.bundleID { throw end("the process of \(name) is now a different app.",.listBundleChanged,index) }
        }
        lastGood = .now
    }
    private func end(_ why: String, _ cause: GuardCause, _ entry: Int? = nil) -> Refusal {
        let refusal = Refusal.stale(why)
        ended = refusal
        loss = GuardLoss(cause,entry:entry)
        onEnd?()
        return refusal
    }
    private func place(_ pid: pid_t) -> Int? { pins.firstIndex { $0.pid == pid } }
    private func shown(_ cause: GuardCause) throws -> [Surface] {
        do { return try machine.onScreen() } catch { throw end("the windows cannot be read.",cause) }
    }
    /// Ends the run for a reason found elsewhere. From here on every image and event is refused.
    package func halt() { if ended == nil { ended = .stale("the run is over.") } }

    // MARK: Capture

    /// Picks the listed windows out of everything ScreenCaptureKit offers. A window that
    /// appeared later is left out, and `keysReach` then refuses to type into its app.
    package func capturable(_ offered: [Surface]) throws -> Set<UInt32> {
        try verify()
        var found = Set<UInt32>()
        for window in offered {
            guard let owner = owners[window.number] else { continue }
            guard owner == window.pid else {
                throw end("another app now has a listed window number.",window.pid == 0 ? .shareOwnerUnreadable : .shareOwner,place(owner))
            }
            found.insert(window.number)
        }
        if let gone = owners.first(where:{ !found.contains($0.key) }) { throw end("a practice window was closed.",.shareMissing,place(gone.value)) }
        return found
    }
    /// Before an image is requested and again before one is used.
    package func checkCapture() throws {
        try verify()
        let windows = try shown(.captureWindowsUnreadable)
        if let gone = owners.first(where:{ number, pid in !windows.contains { $0.number == number && $0.pid == pid } }) {
            throw end("a practice window is no longer on screen.",.captureWindowGone,place(gone.value))
        }
    }
    // Help tags sit at level 200 and take no input. Anything lower can take keys or clicks.
    private func unlisted(_ pid: pid_t, _ windows: [Surface]) -> Bool {
        windows.contains { $0.pid == pid && owners[$0.number] == nil && (0..<200).contains($0.layer) }
    }

    // MARK: Input

    private static let plain: Set<String> = ["return","tab","escape","delete","forwarddelete","left","right","up","down","space"]
    private static let withCommand: Set<String> = ["a","z"]
    // The clipboard is the user's. Pasting it would show it to the model, and copying would replace it.
    private static let clipboard: Set<String> = ["c","v","x"]
    private static let command = Keys.flags(for:["cmd"])

    static func allows(_ chord: [String]) -> Bool {
        guard let key = chord.last else { return false }
        if chord.count == 1 { return plain.contains(key) || (key.count == 1 && Keys.supported(key)) }
        return chord.count == 2 && ["cmd","rightcmd"].contains(chord[0]) && withCommand.contains(key)
    }
    // Return and Tab are allowed keys. Other control characters and the function-key
    // range can act as commands in the receiving app.
    static func allows(text: String) -> Bool {
        text.unicodeScalars.allSatisfy {
            ["\n","\r","\t"].contains($0) || ($0.properties.generalCategory != .control && !(0xF700...0xF8FF).contains($0.value))
        }
    }

    /// Refuses a whole command before its first event, so no part of a refused shortcut is posted.
    package func admit(_ command: Command) throws {
        try verify()
        switch command {
        // The product looks for a name among the installed apps first, so any name could start one.
        case .openApp:
            throw Refusal.launch("open_app is not available in this rehearsal. Nothing was opened or posted. To change apps, click the visible window of \(title). The first click only brings that app forward, so look again before pressing a control in it.")
        case .key(let chord) where chord.count == 2 && ["cmd","rightcmd"].contains(chord[0]) && Self.clipboard.contains(chord[1]):
            throw Refusal.command("The clipboard is not available in this rehearsal. That command posted nothing. Type the text into the field in \(title).")
        case .key(let chord) where !Self.allows(chord):
            throw Refusal.command("\(chord.joined(separator:"+")) is not available in this rehearsal. That command posted nothing. Click the visible controls. To change apps, click a visible window of \(title).")
        case .type(let text) where !Self.allows(text:text):
            throw Refusal.command("Only plain text can be typed in this rehearsal. That command posted nothing.")
        case .click(_,_,let button,_) where button != .left:
            throw Refusal.command("Only the left button is available in this rehearsal. That command posted nothing.")
        default: break
        }
    }

    /// The reason an action would be refused right now, before its first event and before Tandem
    /// reads the front app's controls. An approved act keeps to the product's own path. Only its
    /// open_app is refused here, because a failed launch there blocks all input that follows.
    package func blocked(_ commands: [Command?], approved: Bool) -> Refusal? {
        do {
            var input = false, click = false
            for case let command? in commands {
                if case .openApp = command { try admit(command) }
                if approved { continue }
                try admit(command)
                if case .wait = command { continue }
                if !input, case .click = command { click = true }
                input = true
            }
            if input { _ = try front(click:click) }
            return nil
        } catch { return error as? Refusal ?? .outside(String(describing:error)) }
    }
    /// Closing the Welcome window can leave Tandem in front. A click names its own listed window, so it
    /// may bring a practice app forward from there. Keys and scrolling may not.
    private func front(click: Bool = false) throws -> pid_t {
        guard let pid = machine.front(), names[pid] != nil || (click && pid == getpid()) else {
            throw Refusal.outside("An app outside this rehearsal is in front. No further input was posted. The rehearsal window is \(title).")
        }
        return pid
    }
    /// Where a press went: the front app, the process that owns the focused element, and the listed window.
    private struct Place: Equatable { let front: pid_t, focus: pid_t, window: UInt32? }

    /// Keys go to the window with the keyboard, which can differ from the front app.
    private func keysPlace() throws -> Place {
        try verify()
        let pid = try front()
        guard let focus = machine.keyboard(), focus.pid == pid || helper(focus.pid,of:pid),
              focus.window.map({ owners[$0] == pid }) ?? true else {
            throw Refusal.outside("Another window has the keyboard. No further input was posted. Click the field in \(names[pid] ?? "") and look again.")
        }
        guard try !unlisted(pid,shown(.keyWindowsUnreadable)) else {
            throw Refusal.outside("\(names[pid] ?? "") opened a window that is not part of this rehearsal and is not in the screenshot. No further input was posted.")
        }
        return Place(front:pid,focus:focus.pid,window:focus.window)
    }
    // A web page draws in helper processes that own no window. One counts as its app only when the
    // list allows it for that app and macOS holds that app responsible for it.
    private func helper(_ pid: pid_t, of owner: pid_t) -> Bool {
        pins.contains { $0.pid == owner && $0.webHelpers } && machine.isWebHelper(pid,of:owner)
    }
    // Any listed app may be in front. The first click on another listed window brings it forward.
    @discardableResult private func reaches(_ point: CGPoint, click: Bool = true) throws -> Place {
        _ = try front(click:click)
        guard let hit = machine.hit(point), let owner = owners[hit.window], owner == hit.windowPID,
              let element = hit.elementPID, element == owner || helper(element,of:owner),
              !["AXMenuBar","AXMenuBarItem"].contains(hit.role) else {
            throw Refusal.outside("Something outside the practice windows covers that point and is not in the screenshot. No further input was posted. Choose another point or wait.")
        }
        // The pointer version of Command-W, Command-M and full screen.
        if ["AXCloseButton","AXMinimizeButton","AXFullScreenButton","AXZoomButton"].contains(hit.subrole) {
            throw Refusal.command("Window buttons are not available in this rehearsal. The press was not posted.")
        }
        // The press itself may bring its app forward, so the owner of the window stands for the front app.
        return Place(front:owner,focus:element,window:hit.window)
    }

    package enum Delivery { case planned, bare }
    private var presses: [(event: OSEvent, place: Place)] = []

    /// Called by the poster with the finished event, directly before the system call.
    /// `flags` are the modifiers the finished event carries, including the keyboard layout's own.
    ///
    /// A release always goes out if it ends a press this poster sent, once, at the same place.
    /// Holding it back would leave a key or button down for the owner. Unless the same window of the
    /// same app still receives it, it goes out bare: no text and no modifiers, so it types and
    /// triggers nothing in whatever came forward. A window that cannot be read counts as another one.
    func admit(_ event: OSEvent, flags: UInt64) throws -> Delivery {
        switch event.kind {
        case .sleep: return .planned
        case .keyUp, .mouseUp:
            let down: OSEvent.Kind = event.kind == .keyUp ? .keyDown : .mouseDown
            guard let index = presses.lastIndex(where:{
                $0.event.kind == down && $0.event.key == event.key && $0.event.button == event.button &&
                    $0.event.x == event.x && $0.event.y == event.y
            }) else { throw Refusal.command("Refused a release without its press.") }
            let pressed = presses.remove(at:index).place
            let now: Place? = if event.kind == .keyUp { try? keysPlace() }
                              else if let x = event.x, let y = event.y { try? reaches(CGPoint(x:x,y:y)) } else { nil }
            return pressed.window != nil && now == pressed ? .planned : .bare
        case .keyDown:
            try admitKey(event,flags)
            let place = try keysPlace()
            // The rest of a shortcut goes only where its first key went.
            guard presses.allSatisfy({ $0.place == place && place.window != nil }) else {
                throw Refusal.outside("The keyboard moved to another window during a shortcut. No further input was posted. Look again.")
            }
            presses.append((event,place))
        case .mouseMove, .mouseDown, .scroll:
            guard presses.isEmpty else { throw Refusal.command("Dragging is not available in this rehearsal.") }
            guard event.button == .left, flags == 0, let x = event.x, let y = event.y else {
                throw Refusal.command("Only a plain left click is available in this rehearsal.")
            }
            try verify()
            let place = try reaches(CGPoint(x:x,y:y),click:event.kind != .scroll)
            // The window server may route a scroll by the actual pointer.
            if event.kind == .scroll { try reaches(machine.pointer(),click:false) }
            if event.kind == .mouseDown { presses.append((event,place)) }
        }
        return .planned
    }
    private func admitKey(_ event: OSEvent, _ flags: UInt64) throws {
        let refused = Refusal.command("That key is not available in this rehearsal.")
        guard let key = event.key else { throw refused }
        let held = presses.compactMap(\.event.key)
        if let text = event.text {
            guard held.isEmpty, flags == 0, Self.allows(text:text) else { throw refused }
        } else if Keys.isModifier(key) {
            guard held.isEmpty, ["cmd","rightcmd"].contains(key), flags == Self.command else { throw refused }
        } else if held.isEmpty {
            // Shift and Option appear only when the layout needs them to type one character.
            let layer = key.count == 1 ? Keys.flags(for:["shift","option"]) : 0
            guard Self.allows([key]), flags & ~layer == 0 else { throw refused }
        } else {
            guard Self.allows(held + [key]), flags == Self.command else { throw refused }
        }
    }
}

/// Live lookups. Reads only.
@MainActor package final class Desktop: Confinement.Machine {
    package init() {}
    package func running(_ pid: pid_t) throws -> Confinement.Running? {
        let started: Int64
        switch Kernel.start(pid) {
        case .at(let time): started = time
        case .gone: return nil
        case .unread: throw Confinement.Unread(.listProcessUnreadable)
        }
        var buffer = [UInt8](repeating:0,count:4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid,&buffer,UInt32(buffer.count))
        guard length > 0 else { throw Confinement.Unread(.listPathUnreadable) }
        let path = String(decoding:buffer.prefix(Int(length)),as:UTF8.self)
        var file = stat()
        guard stat(path,&file) == 0 else { throw Confinement.Unread(.listFileUnreadable) }
        func micros(_ time: timespec) -> Int64 { Int64(time.tv_sec) * 1_000_000 + Int64(time.tv_nsec) / 1000 }
        return .init(started:started,
                     bundleID:NSRunningApplication(processIdentifier:pid)?.bundleIdentifier,executable:path,
                     stamp:.init(file:file.st_ino,size:file.st_size,modified:micros(file.st_mtimespec),changed:micros(file.st_ctimespec)))
    }
    package func digest(_ path: String) -> String? {
        guard let data = try? Data(contentsOf:URL(fileURLWithPath:path),options:.mappedIfSafe) else { return nil }
        return SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
    }
    package func name(_ pid: pid_t) -> String? { NSRunningApplication(processIdentifier:pid)?.localizedName }
    package func front() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    package func pointer() -> CGPoint { Displays.pointer }

    private func read(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element,key as CFString,&value) == .success ? value : nil
    }
    private func child(_ element: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = read(element,key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    private func owner(_ element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element,&pid) == .success ? pid : nil
    }
    // The system's own WebKit page process, which launchd starts. Its parent says nothing, so ask
    // macOS which app is responsible for it. No answer means no.
    package func isWebHelper(_ pid: pid_t, of owner: pid_t) -> Bool {
        typealias Responsible = @convention(c) (pid_t) -> pid_t
        guard let path = (try? running(pid))?.executable, path.hasPrefix("/System/"), path.hasSuffix(Self.webHelper),
              let call = dlsym(UnsafeMutableRawPointer(bitPattern:-2),"responsibility_get_pid_responsible_for_pid") else { return false }
        return unsafeBitCast(call,to:Responsible.self)(pid) == owner
    }
    static let webHelper = "/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"
    package func keyboard() -> Confinement.Focus? {
        // Tandem's own panel can hold the keyboard without becoming the front app.
        if NSApp?.keyWindow != nil { return .init(pid:getpid(),window:nil) }
        let system = AXUIElementCreateSystemWide(), app = child(system,kAXFocusedApplicationAttribute)
        let focus = child(system,kAXFocusedUIElementAttribute).flatMap(owner)
        guard let pid = focus == getpid() ? app.flatMap(owner) : focus ?? app.flatMap(owner) else { return nil }
        return .init(pid:pid,window:app.flatMap { child($0,kAXFocusedWindowAttribute) }.flatMap(number))
    }
    // Accessibility gives no window number. The one window of that process with exactly these bounds is it.
    private func number(_ window: AXUIElement) -> UInt32? {
        guard let pid = owner(window), let place = read(window,kAXPositionAttribute), let extent = read(window,kAXSizeAttribute),
              CFGetTypeID(place) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID() else { return nil }
        var frame = CGRect.zero
        guard AXValueGetValue(place as! AXValue,.cgPoint,&frame.origin), AXValueGetValue(extent as! AXValue,.cgSize,&frame.size) else { return nil }
        let same = ((try? onScreen()) ?? []).filter { $0.pid == pid && $0.bounds == frame }
        return same.count == 1 ? same[0].number : nil
    }
    package func hit(_ point: CGPoint) -> Confinement.Hit? {
        let number = NSWindow.windowNumber(at:Displays.toAppKit(point),belowWindowWithWindowNumber:0)
        guard number > 0, let id = CGWindowID(exactly:number),
              let row = (CGWindowListCopyWindowInfo(.optionIncludingWindow,id) as? [[String:Any]])?.first,
              let pid = row[kCGWindowOwnerPID as String] as? pid_t else { return nil }
        var element: AXUIElement?
        AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(point.x),Float(point.y),&element)
        return .init(window:id,windowPID:pid,elementPID:element.flatMap(owner),
                     role:element.flatMap { read($0,kAXRoleAttribute) as? String } ?? "",
                     subrole:element.flatMap { read($0,kAXSubroleAttribute) as? String } ?? "")
    }
    package func onScreen() throws -> [Confinement.Surface] {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] else {
            throw Confinement.Unread(.captureWindowsUnreadable)
        }
        return rows.compactMap { row in
            guard let number = row[kCGWindowNumber as String] as? UInt32, let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  row[kCGWindowAlpha as String] as? Double != 0,
                  let area = row[kCGWindowBounds as String] as? NSDictionary, let rect = CGRect(dictionaryRepresentation:area),
                  rect.width > 1, rect.height > 1 else { return nil }
            return .init(number:number,pid:pid,layer:row[kCGWindowLayer as String] as? Int ?? 0,bounds:rect)
        }
    }
}
#endif
