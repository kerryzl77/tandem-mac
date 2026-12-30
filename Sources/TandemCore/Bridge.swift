import AppKit
import TandemInput

public struct FrameRecord: Sendable, Equatable {
    // A screenshot's name. The random part cannot be guessed, so a model that cites it has received it.
    public static func name(_ serial: Int) -> String {
        "f_\(serial)_" + String((0..<5).map { _ in "abcdefghjkmnpqrstuvwxyz23456789".randomElement()! })
    }
    public let id: String
    public let mapping: Mapping
    public let layout: [DisplayGeometry]
    public let front: pid_t?

    public init(id: String, mapping: Mapping, layout: [DisplayGeometry], front: pid_t?) {
        self.id = id
        self.mapping = mapping
        self.layout = layout
        self.front = front
    }
}

/// Keep frame metadata (not JPEGs). A ticket is taken at arrival, before
/// waiting for earlier batches. User input invalidates every waiting ticket.
@MainActor
public final class ToolBridge {
    public let executor: TandemInput.Executor
    public private(set) var lastClick: CGPoint?
    public var clearPointer: ((CGPoint) -> Bool)?
    private var frames: [FrameRecord] = []
    private let layout: () -> [DisplayGeometry]
    private let front: () -> pid_t?
    private let messageField: (CGPoint?) -> Bool
    public typealias Focus = (role: String, label: String, window: String)
    private let focus: () -> Focus
    private let editing: () -> Bool
    private let draft: () -> String?
    private let sendLike: (CGPoint) -> Bool
    private let validate: (OSEvent) throws -> Void
    private let appName: () -> String
    private let targetAt: (CGPoint) -> ClickTarget?
    package var assistantComposer: ((CGPoint?) -> Message?)?
    // Only for the non-desktop event sink. A posted key is not evidence
    // that the field accepted it before the batch clicks the next control.
    package var insertionCheck: ((String) -> (@MainActor () -> Bool)?)?
    // A frame refresh is not proof that a failed or interrupted edit landed.
    // The session owns this state so it also survives transport replacement.
    package var assistantEdit: ((String?,String,DesktopSafety.EditorIdentity) -> Void)?
    package var onBodyEdit: ((AXUIElement?,String?) -> Void)?
    package var holdDraftEdit: ((String,String?,Act.SendIntent?) -> Bool)?

    private func heldEdit(_ command: Command, intent:Act.SendIntent?, at point: CGPoint? = nil) -> Bool {
        guard let holdDraftEdit else { return false }
        let text: String?
        switch command {
        case .type(let value): text = value
        case .key(let keys) where ["a","delete","backspace","forwarddelete","del","v","x"].contains(keys.last ?? ""): text = nil
        default: return false
        }
        guard let name = Self.recipient(point.flatMap { targetAt($0)?.label } ?? focus().label,app:appName()) else { return false }
        return holdDraftEdit(name,text,intent)
    }
    package var onAttachment: ((String,AXUIElement?) -> Void)?
    private var authorized: (frame: String, target: ApprovalTarget, draft: Message)?
    private var clicked: ClickTarget?
    private var needsNewest = false
    private var launchFailed = false
    private(set) var busy = false
    var queuedCount: Int { queue.count }
    private var queue: [CheckedContinuation<Void, Never>] = []

    public init(executor: TandemInput.Executor,
                layout: @escaping () -> [DisplayGeometry] = Displays.all,
                front: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
                appName: (() -> String)? = nil,
                targetAt: ((CGPoint) -> ClickTarget?)? = nil,
                messageField: ((CGPoint?) -> Bool)? = nil,
                focus: (() -> Focus)? = nil,
                editing: (() -> Bool)? = nil,
                draft: (() -> String?)? = nil,
                sendLike: @escaping (CGPoint) -> Bool = DesktopSafety.sendLike,
                validate: @escaping (OSEvent) throws -> Void = { _ in }) {
        self.executor = executor
        self.draft = draft ?? { executor.usesDesktop ? DesktopSafety.draft() : nil }
        self.layout = layout
        self.front = front
        self.appName = appName ?? { executor.usesDesktop ? NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown" : "unknown" }
        self.targetAt = targetAt ?? { executor.usesDesktop ? DesktopSafety.clickTarget($0) : nil }
        self.messageField = messageField ?? { executor.usesDesktop && DesktopSafety.isComposer(at: $0) }
        self.focus = focus ?? { executor.usesDesktop ? DesktopSafety.focusedControl() : ("","","") }
        self.editing = editing ?? { executor.usesDesktop && DesktopSafety.textFocused() }
        self.sendLike = sendLike
        self.validate = validate
    }

    public func record(id: String, mapping: Mapping) {
        record(FrameRecord(id: id, mapping: mapping, layout: layout(), front: front()))
    }

    public func record(_ frame: FrameRecord) {
        frames.removeAll { $0.id == frame.id }
        frames.append(frame)
        if frames.count > 64 { frames.removeFirst() }
    }

    private func fresh(_ frame: FrameRecord) -> Bool {
        !frame.layout.isEmpty && frames.contains(frame) && layout() == frame.layout
    }

    private static func hasReturn(_ text: String) -> Bool {
        text.unicodeScalars.contains { "\r\n\u{3}\u{2028}\u{2029}\u{85}".unicodeScalars.contains($0) }
    }

    private func literal(_ text: String) -> Bool {
        executor.usesDesktop && (text.count >= 96 || Self.hasReturn(text))
    }

    private func activationRisk(key: String?, text: String? = nil, destination: CGPoint? = nil) -> String? {
        let returns = key == "return" || Self.hasReturn(text ?? "")
        guard returns || key == "space" || text?.contains(" ") == true else { return nil }
        // A batch that first moves to an editable composer must not inherit the old
        // Send button's focus. The event check still validates the real focus after the click.
        if !returns, let destination, messageField(destination) { return nil }
        let control = focus()
        if control.role == "AXButton", DesktopSafety.sendLikeLabel(control.label) {
            return "Key may activate \(control.label)."
        }
        if returns && (messageField(nil) || (destination != nil && messageField(destination))
                       || (executor.usesDesktop && DesktopSafety.assistantSubmission(at:nil) != nil)
                       || (!executor.usesDesktop && assistantComposer?(nil) != nil)) {
            return "Return may send a message."
        }
        return nil
    }

    private func validationError(_ commands: [Command]) -> String? {
        let invalid = "Invalid command batch"
        for (index, command) in commands.enumerated() {
            let last = index == commands.count - 1
            let onlyWaitsFollow = commands.dropFirst(index + 1).allSatisfy {
                if case .wait = $0 { return true }
                return false
            }
            switch command {
            case .click(let x, let y, _, let count):
                guard (1...2).contains(count), x >= 0, y >= 0 else { return invalid }
            case .scroll(let x, let y, let dx, let dy):
                guard Int32(exactly: dx) != nil, Int32(exactly: dy) != nil, x >= 0, y >= 0 else { return invalid }
            case .type(let text) where Self.hasReturn(text):
                guard onlyWaitsFollow else { return Act.returnRule }
            case .key(let keys):
                guard let key = keys.last, !Keys.isModifier(key), Keys.supported(key),
                      keys.dropLast().allSatisfy(Keys.isModifier), Set(keys).count == keys.count else { return invalid }
                guard key != "return" || onlyWaitsFollow else { return Act.returnRule }
            case .openApp(let name):
                guard last, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !name.contains("/"), !name.contains(":") else { return invalid }
            case .wait(let ms): if !(0...5000).contains(ms) { return invalid }
            case .type: break
            }
        }
        return nil
    }

    public func run(_ act: Act, ticket: UInt64? = nil, confirmed: Bool = false) async -> BatchResult {
        let arrival = ticket ?? executor.generation
        if busy { await withCheckedContinuation { queue.append($0) } }
        busy = true
        defer {
            if queue.isEmpty { busy = false } else { queue.removeFirst().resume() }
        }
        lastClick = nil
        clicked = nil
        let before = executor.postedCharacters
        var result = await perform(act, arrival: arrival, confirmed: confirmed)
        if result.results.contains(where: { $0.status == "failed" || $0 == .interrupted }) {
            requireNewFrame()
        } else if !result.results.isEmpty, result.results.allSatisfy({ $0 == .ok }) {
            needsNewest = false
        }
        result.posted_characters = executor.postedCharacters - before
        result.front_app = appName()
        if case .openApp(let requested) = act.commands.last, result.results.last == .ok,
           let opened = executor.openedApplication, !opened.isTerminated {
            result.note = Self.launchNote(requested:requested, displayName:result.front_app,
                                          bundleID:opened.bundleIdentifier,
                                          opened:opened.processIdentifier, front:front())
        }
        result.click = clicked
        return result
    }

    // The host's display name may differ from the requested product. Explain
    // the match only while that same process owns the foreground.
    static func launchNote(requested: String, displayName: String?, bundleID: String?,
                           opened: pid_t, front: pid_t?) -> String? {
        guard opened == front, let displayName, !displayName.isEmpty,
              displayName.caseInsensitiveCompare(requested) != .orderedSame,
              let bundleID, !bundleID.isEmpty else { return nil }
        return "Opened \(String(reflecting:requested)). The same app is in front as \(String(reflecting:displayName)) (\(bundleID))."
    }

    public func requireNewFrame() {
        frames.removeAll()
        lastClick = nil
        clicked = nil
        needsNewest = true
    }

    // Reveal the actual element before reading its AX label, including
    // model-flagged commands that go directly to the approval sheet.
    private func reveal(_ act: Act) async {
        guard let clearPointer, let frame = frames.first(where:{ $0.id == act.frame_id }), fresh(frame) else { return }
        for command in act.commands {
            switch command {
            case .click(let x,let y,_,_), .scroll(let x,let y,_,_):
                guard (0..<frame.mapping.shotW).contains(x), (0..<frame.mapping.shotH).contains(y) else { continue }
                let p = frame.mapping.toGlobal(Double(x),Double(y))
                if clearPointer(CGPoint(x:p.x,y:p.y)) { try? await Task.sleep(for:.milliseconds(35)) }
            default: break
            }
        }
    }

    // Pin each independent target before posting anything. Adjacent controls
    // can share a title (for example "+"), so also compare AX identity and bounds.
    private struct PinnedControl: Equatable {
        let target: ClickTarget
        let element: AXUIElement?
        let bounds: CGRect
        let description: String?
    }

    private enum ControlKind { case field, nextFieldOrButton, button }
    private func control(at point: CGPoint, pid: pid_t, kind: ControlKind) -> PinnedControl? {
        guard front() == pid, let target = targetAt(point), target.windowID > 0,
              !target.label.isEmpty, !DesktopSafety.sendLikeLabel(target.label), !sendLike(point)
        else { return nil }
        switch kind {
        case .field: guard target.role == "AXTextField" else { return nil }
        case .nextFieldOrButton:
            guard target.role == "AXTextField" || target.role == "AXButton" else { return nil }
        case .button:
            guard ["AXButton","AXCheckBox","AXRadioButton","AXIncrementArrow","AXDecrementArrow"].contains(target.role) else { return nil }
        }
        guard executor.usesDesktop else {
            return PinnedControl(target:target,element:nil,bounds:.zero,description:nil)
        }
        var hit: AXUIElement?, owner: pid_t = 0
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(point.x),Float(point.y),&hit) == .success,
              let hit, AXUIElementGetPid(hit,&owner) == .success, owner == pid else { return nil }
        func attribute(_ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(hit,key as CFString,&value) == .success else { return nil }
            return value
        }
        var origin = CGPoint.zero, size = CGSize.zero
        guard let pos = attribute(kAXPositionAttribute), let extent = attribute(kAXSizeAttribute),
              CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID(),
              AXValueGetValue(pos as! AXValue,.cgPoint,&origin), AXValueGetValue(extent as! AXValue,.cgSize,&size),
              CGRect(origin:origin,size:size).contains(point), attribute(kAXEnabledAttribute) as? Bool == true
        else { return nil }
        return PinnedControl(target:target,element:hit,bounds:CGRect(origin:origin,size:size),
                      description:attribute(kAXDescriptionAttribute) as? String)
    }

    private func perform(_ act: Act, arrival: UInt64, confirmed: Bool) async -> BatchResult {
        let approval = confirmed ? authorized : nil
        authorized = nil
        let count = act.commands.count
        func all(_ row: CommandResult, _ note: String? = nil) -> BatchResult {
            BatchResult(Array(repeating: row, count: max(1, count)), note: note)
        }
        let commands = act.commands.compactMap { $0 }
        guard !act.frame_id.isEmpty, (1...3).contains(count), count == commands.count
        else { return all(.invalid, "Invalid command batch") }
        if let reason = validationError(commands) { return all(.invalid, reason) }
        if executor.stopReason != nil || executor.generation != arrival || Task.isCancelled {
            return all(.interrupted, executor.stopReason)
        }
        if needsNewest && frames.last?.id != act.frame_id { return all(.stale, "Use the latest result frame.") }
        if launchFailed && commands.contains(where: {
            switch $0 { case .openApp, .wait: return false; default: return true }
        }) {
            return all(.stale, "Launch failed. Retry open_app successfully before desktop input.")
        }
        guard let frame = frames.first(where: { $0.id == act.frame_id }), fresh(frame) else { return all(.stale) }

        if !confirmed { await reveal(act) }
        if confirmed && front() != frame.front { return all(.stale) }
        if let approval, approval.frame != act.frame_id || message(act) != approval.draft {
            return all(.stale)
        }

        let grouped = act.multipleClicks
        // An edit can end at another field or a visible, non-message button.
        // Both targets are pinned before clicking and the first edit must land.
        let form: Bool
        if grouped, commands.count == 3, case .type(let text) = commands[1] {
            guard !text.isEmpty, !Self.hasReturn(text) else { return all(.invalid) }
            form = true
        } else { form = false }
        func kind(_ index: Int) -> ControlKind {
            form ? (index == 0 ? .field : .nextFieldOrButton) : .button
        }
        var targets = [PinnedControl]()
        var points = [CGPoint]()
        if grouped {
            let single = "Use one click at a time here. Check the new screenshot."
            guard !confirmed, frames.last?.id == act.frame_id, let pid = frame.front else { return all(.stale,single) }
            for (index,command) in commands.enumerated() {
                if form && index == 1 { continue }
                guard case .click(let x,let y,.left,1) = command, x < frame.mapping.shotW, y < frame.mapping.shotH
                else { return all(.invalid,single) }
                let p = frame.mapping.toGlobal(Double(x),Double(y))
                let point = CGPoint(x:p.x,y:p.y)
                guard !points.contains(point), let hit = control(at:point,pid:pid,kind:kind(index)),
                      targets.first.map({ $0.target.windowID == hit.target.windowID }) ?? true,
                      !targets.contains(where:{ $0.element != nil && $0.element == hit.element })
                else { return all(.invalid,single) }
                if form, index == 2, hit.target.role == "AXButton", messageField(points[0]) {
                    return all(.invalid,"Draft the message first. Request submission separately on the new frame.")
                }
                points.append(point)
                targets.append(hit)
            }
        }

        // Inspect both the current focus and a prospective field before any
        // prefix (e.g. type + return) can be posted. Never replay a prefix.
        var destination: CGPoint?
        for (index, command) in commands.enumerated() {
            if heldEdit(command,intent:act.send,at:destination) {
                return all(.skipped,"Leave the old draft untouched. Report the observed result.")
            }
            switch command {
            case .click(let x, let y, _, _), .scroll(let x, let y, _, _):
                guard x < frame.mapping.shotW, y < frame.mapping.shotH else { return all(.invalid) }
                let p = frame.mapping.toGlobal(Double(x), Double(y))
                if case .click = command { destination = CGPoint(x:p.x, y:p.y) }
                if !grouped, case .click = command,
                   sendLike(CGPoint(x:p.x,y:p.y)) || (executor.usesDesktop && DesktopSafety.assistantSubmission(at:destination) != nil) {
                    guard index == count - 1 else { return all(.invalid) }
                    if confirmed { continue }
                    return all(.confirm, "Confirm the action before running this batch.")
                }
            case .key(let chord) where !confirmed:
                if let risk = activationRisk(key:chord.last, destination:destination) { return all(.confirm, risk) }
            case .type(let text) where !confirmed:
                if literal(text) && (destination != nil || DesktopSafety.editor(for:text) != nil) { continue }
                if let risk = activationRisk(key:nil, text:text, destination:destination) { return all(.confirm, risk) }
            default: break
            }
        }

        var formValue: (@MainActor () -> Bool)?
        var rows: [CommandResult] = []
        for (index,command) in commands.enumerated() {
            do {
                if grouped && index > 0 && executor.usesDesktop {
                    try await Task.sleep(for:.milliseconds(90))
                }
                try executor.check(arrival)
                guard fresh(frame) else { throw InputFailure.stale }
                guard !heldEdit(command,intent:act.send) else { throw InputFailure.stale }
                var verify: (@MainActor () -> Bool)?
                if executor.usesDesktop {
                    switch command {
                    case .type, .key:
                        let field = DesktopSafety.focusedControl()
                        if field.role == "AXTextArea" {
                            onBodyEdit?(DesktopSafety.activeWindow(),nil)
                        } else if field.role == "AXTextField", let name = Self.recipient(field.label,app:appName()) {
                            onBodyEdit?(DesktopSafety.activeWindow(),name)
                        }
                    default: break
                    }
                }
                var attachment: (String,AXUIElement?)?
                if case .type(let text) = command {
                    guard let pid = frame.front, pid == front() else { throw InputFailure.stale }
                    if form {
                        let field = targets[0]
                        guard let first = points.first, control(at:first,pid:pid,kind:.field) == field else {
                            throw InputFailure.stale
                        }
                        if executor.usesDesktop {
                            guard DesktopSafety.element(at:nil) == field.element else { throw InputFailure.stale }
                        } else {
                            let current = focus()
                            guard current.role == field.target.role, current.label == field.target.label,
                                  current.window == field.target.window else { throw InputFailure.stale }
                        }
                    }
                    let assistant = executor.usesDesktop && NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.openai.codex"
                    if literal(text) || assistant {
                        if !rows.isEmpty { try await Task.sleep(for:.milliseconds(40)) }
                        try executor.check(arrival)
                        let edit = DesktopSafety.editor(for:text)
                        if assistant, let edit {
                            assistantEdit?(edit.replacesAll ? nil : edit.original,edit.expected,edit.identity)
                            verify = edit.inserted
                        }
                        if literal(text), let editor = edit {
                            let posted = try await executor.paste(text,mapping:frame.mapping,ticket:arrival,validate:{ event in
                                guard self.front() == pid, self.fresh(frame) else { throw InputFailure.stale }
                                if event.kind == .keyDown && !editor.current() { throw InputFailure.stale }
                                try self.validate(event)
                            },matches:editor.inserted)
                            if posted {
                                rows.append(.ok)
                                continue
                            }
                            guard !Self.hasReturn(text) else {
                                throw InputFailure.unavailable("The clipboard is busy. No paragraphs inserted. Keep the draft and retry when the clipboard is available.")
                            }
                            guard editor.current() else { throw InputFailure.stale }
                            verify = editor.inserted
                        }
                        if Self.hasReturn(text) {
                            throw InputFailure.unavailable("Focus the multiline editor before typing. No text inserted.")
                        }
                    }
                    if commands.dropFirst(index + 1).contains(where: {
                        if case .click = $0 { return true }
                        if case .key(let keys) = $0 { return keys.last == "return" }
                        return false
                    }) {
                        if executor.usesDesktop {
                            guard let editor = DesktopSafety.editor(for:text,allowSingleLine:true), editor.current() else {
                                throw InputFailure.unavailable("Focus a readable field before typing and submitting together. No text entered.")
                            }
                            verify = editor.inserted
                        } else { verify = insertionCheck?(text) }
                        if form {
                            guard let verify else { throw InputFailure.stale }
                            formValue = verify
                        }
                    }
                    if !confirmed, !rows.isEmpty, activationRisk(key:nil,text:text) != nil {
                        throw InputFailure.unavailable("Focus changed. Check the composer before typing.")
                    }
                }
                // Recheck at the actual key, since an earlier click can move focus.
                // Never replay a partially applied batch for confirmation.
                if case .key(let chord) = command, let key = chord.last,
                   ["delete", "forwarddelete"].contains(key), !confirmed, !editing() {
                    if rows.isEmpty { return all(.confirm, "Deletion outside a text field.") }
                    return BatchResult(rows + Array(repeating: .skipped, count: count - rows.count),
                                       note: "No focused text field. Request confirmation separately for deletion.")
                }
                try await executor.execute(command, mapping: frame.mapping, ticket: arrival) { event in
                    if event.kind == .keyDown, !confirmed,
                       let risk = self.activationRisk(key:event.key, text:event.text) {
                        throw InputFailure.unavailable("Focus changed. " + risk + " Request confirmation separately.")
                    }
                    if case .type = command, frame.front != self.front() { throw InputFailure.stale }
                    if event.kind == .mouseDown || event.kind == .scroll {
                        guard self.fresh(frame) else { throw InputFailure.stale }
                    }
                    try self.validate(event)
                    // A pointer move can expose a different button after the
                    // countdown. Recheck immediately before posting activation.
                    if let approval, event.kind == .mouseDown || event.kind == .keyDown {
                        let (target,draft) = self.reviewSnapshot(act,inspectMessage:true)
                        guard approval.frame == act.frame_id, target == approval.target,
                              draft == approval.draft else { throw InputFailure.stale }
                    }
                    if event.kind == .mouseDown, let x = event.x, let y = event.y {
                        let point = CGPoint(x:x,y:y)
                        if executor.usesDesktop, let name = DesktopSafety.attachmentName(at:point) {
                            attachment = (name,DesktopSafety.activeWindow())
                        }
                        if grouped {
                            let pinned = targets[form && index == 2 ? 1 : index]
                            guard let pid = frame.front, self.frames.last?.id == frame.id,
                                  self.control(at:point,pid:pid,kind:kind(index)) == pinned else { throw InputFailure.stale }
                            if form, index == 2, pinned.target.role == "AXButton" {
                                guard formValue?() == true, !self.messageField(nil),
                                      self.control(at:points[0],pid:pid,kind:.field) == targets[0]
                                else { throw InputFailure.stale }
                            }
                            self.clicked = pinned.target
                        } else { self.clicked = self.targetAt(point) }
                    }
                }
                if let verify {
                    let deadline = ContinuousClock.now + .milliseconds(300)
                    while !verify() {
                        try executor.check(arrival)
                        guard .now < deadline else {
                            throw InputFailure.unavailable("Typing was posted but the field did not match. Submission skipped. Inspect the field before correcting it.")
                        }
                        try await Task.sleep(for:.milliseconds(15))
                    }
                }
                if case .click(let x, let y, _, _) = command {
                    let p = frame.mapping.toGlobal(Double(x), Double(y))
                    lastClick = CGPoint(x: p.x, y: p.y)
                    if let attachment { onAttachment?(attachment.0,attachment.1) }
                }
                if case .openApp = command { launchFailed = false }
                rows.append(.ok)
            } catch {
                if case .openApp = command { launchFailed = true }
                let remaining = count - rows.count
                if case InputFailure.stale = error {
                    return BatchResult(rows + Array(repeating: .stale, count: remaining))
                }
                if error is CancellationError || error as? InputFailure == .interrupted {
                    return BatchResult(rows + Array(repeating: .interrupted, count: remaining),
                                       note: executor.stopReason ?? "User input interrupted the batch.")
                }
                return BatchResult(rows + [.failed] + Array(repeating: .skipped, count: remaining - 1),
                                   note: String(describing: error))
            }
        }
        return BatchResult(rows)
    }
}

public enum DesktopSafety {
    private static let textRoles = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"]

    static func textFocused() -> Bool {
        var focus: CFTypeRef?, role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString,
                                            &focus) == .success, let focus,
              CFGetTypeID(focus) == AXUIElementGetTypeID(),
              AXUIElementCopyAttributeValue(focus as! AXUIElement, kAXRoleAttribute as CFString, &role) == .success
        else { return false }
        return textRoles.contains(role as? String ?? "")
    }

    @MainActor static func clickTarget(_ point: CGPoint) -> ClickTarget {
        let number = NSWindow.windowNumber(at: Displays.toAppKit(point), belowWindowWithWindowNumber: 0)
        let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(number)) as? [[String: Any]]
        let row = rows?.first
        var element: AXUIElement?
        AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element)
        func value(_ key: String) -> String? {
            guard let element else { return nil }
            var text: CFTypeRef?
            AXUIElementCopyAttributeValue(element, key as CFString, &text)
            guard let string = text as? String, !string.isEmpty else { return nil }
            return String(string.prefix(100))
        }
        let role = value(kAXRoleAttribute) ?? "unknown"
        var app = row?[kCGWindowOwnerName as String] as? String ?? "unknown"
        var title = row?[kCGWindowName as String] as? String ?? ""
        // The window server owns the menu bar surface. An ordinary menu
        // item's accessibility owner identifies the application itself.
        if let element {
            var pid: pid_t = 0
            if role == kAXMenuBarItemRole, AXUIElementGetPid(element, &pid) == .success,
               let owner = NSRunningApplication(processIdentifier: pid)?.localizedName {
                app = owner
            }
            if title.isEmpty {
                var parent: CFTypeRef?, name: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &parent) == .success,
                   let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() {
                    AXUIElementCopyAttributeValue(parent as! AXUIElement, kAXTitleAttribute as CFString, &name)
                    title = name as? String ?? ""
                }
            }
        }
        let label = value(kAXTitleAttribute) ?? value(kAXDescriptionAttribute)
            ?? (role == kAXStaticTextRole ? value(kAXValueAttribute) : nil)
        return ClickTarget(app: app, window: title.isEmpty ? "untitled" : title,
                           role: role, label: label ?? "", windowID: number)
    }

    static func sendLikeLabel(_ label: String) -> Bool {
        label.range(of: #"(?i)\b(send|delete|pay|purchase|submit|steer|queue|post|publish|reply|comment)\b|发送|删除|支付|发布|回复|评论"#, options: .regularExpression) != nil
    }

    /// Inspect the local accessibility tree. A remote call cannot declare
    /// its own target safe. The app can supply a stricter policy.
    public static func sendLike(_ point: CGPoint) -> Bool {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y),
                                               &element) == .success, let element else { return false }
        return sendLikeControl { attribute in
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
            return value as? String
        }
    }

    static func sendLikeControl(_ read: (String) -> String?) -> Bool {
        for attribute in [kAXTitleAttribute, kAXDescriptionAttribute] {
            if let label = read(attribute), sendLikeLabel(label) { return true }
        }
        // AXValue is the draft in a text field. Custom controls may expose
        // their only action label there, so keep checking unknown roles.
        guard !textRoles.contains(read(kAXRoleAttribute) ?? "") else { return false }
        return read(kAXValueAttribute).map(sendLikeLabel) ?? false
    }
}

extension ToolBridge {
    public struct ApprovalTarget: Equatable {
        public let label: String
        let pid: pid_t?
        let window: Int?
        let element: AXUIElement?
        let focused: AXUIElement?
    }

    // A countdown is possible only for the latest frame, a foreground composer and a
    // single bare Send control or Return. Compare the whole draft and destination again
    // when the review closes. These values stay local.
    package struct Message: Equatable {
        package let destination: String
        package let text: String
        package let attachments: [String]
        package let assistant: Bool
        package let editor: DesktopSafety.EditorIdentity?
        package var payload: String { assistant ? DesktopSafety.assistantPayload(text) : text }
        package init(destination: String, text: String, assistant: Bool = false,
                     editor: DesktopSafety.EditorIdentity? = nil, attachments: [String] = []) {
            self.attachments = attachments
            self.editor = editor
            self.destination = destination
            self.text = text
            self.assistant = assistant
        }
    }
    // A window title can be an app name, a mailbox or an unrelated document. Use
    // the focused composer's addressed accessibility label as the recipient.
    static func recipient(_ label: String, app: String) -> String? {
        let name = label.replacingOccurrences(of:#"(?i)^(?:message(?: to)? |reply to |send a message to |发消息给|发送给)"#,
            with:"",options:.regularExpression).trimmingCharacters(in:.whitespacesAndNewlines)
        guard name != label.trimmingCharacters(in:.whitespacesAndNewlines),
              name.caseInsensitiveCompare(app) != .orderedSame,
              !name.isEmpty, !name.contains(where:\.isNewline) else { return nil }
        return name
    }

    private func oneAction(_ act: Act) -> Bool {
        !act.commands.isEmpty && act.commands.dropFirst().allSatisfy {
            if case .wait = $0 { return true }
            return false
        }
    }

    package func reviewPoint(_ act: Act) -> CGPoint? {
        guard let frame = frames.last, frame.id == act.frame_id else { return nil }
        return submissionPoint(act,frame:frame)
    }
    private func submissionPoint(_ act: Act, frame: FrameRecord) -> CGPoint? {
        guard oneAction(act), case .click(let x,let y,.left,1) = act.commands[0],
              (0..<frame.mapping.shotW).contains(x), (0..<frame.mapping.shotH).contains(y) else { return nil }
        let p = frame.mapping.toGlobal(Double(x),Double(y))
        return CGPoint(x:p.x,y:p.y)
    }

    private func message(_ act: Act, inspectAssistant:Bool = true) -> Message? {
        guard let frame = frames.last, frame.id == act.frame_id, fresh(frame),
              let pid = frame.front, front() == pid, oneAction(act) else { return nil }
        let point = submissionPoint(act,frame:frame)
        guard point != nil || act.commands[0] == .key(["return"]) else { return nil }
        if !executor.usesDesktop, let assistantComposer { return assistantComposer(point) }
        if inspectAssistant, executor.usesDesktop, let submission = DesktopSafety.assistantSubmission(at:point) {
            return Message(destination:"Codex",text:submission.text,assistant:true,
                           editor:.init(submission.field,submission.window),attachments:DesktopSafety.attachmentLabels())
        }
        guard messageField(nil), let text = draft(), !text.isEmpty else { return nil }
        let current = focus()
        guard ["AXTextArea","AXTextField"].contains(current.role), !current.window.isEmpty,
              let destination = Self.recipient(current.label,app:appName()) else { return nil }
        switch act.commands[0] {
        case .click(let x,let y,.left,1):
            guard (0..<frame.mapping.shotW).contains(x), (0..<frame.mapping.shotH).contains(y) else { return nil }
            let p = frame.mapping.toGlobal(Double(x),Double(y))
            let point = CGPoint(x:p.x,y:p.y)
            guard !executor.usesDesktop || DesktopSafety.belongsToDraft(point),
                  let hit = targetAt(point), hit.app == appName(), hit.window == current.window,
                  hit.role == "AXButton", ["send","send message","发送","发送消息"].contains(hit.label.lowercased())
                  else { return nil }
        case .key(["return"]):
            guard !executor.usesDesktop || DesktopSafety.belongsToDraft(nil) else { return nil }
        default: return nil
        }
        return Message(destination:destination,text:text,
                       attachments:executor.usesDesktop ? DesktopSafety.attachmentLabels() : [])
    }

    package enum Review: Equatable {
        case approved, declined, alreadyAttempted, invalidated(Change)
        package enum Change: String {
            case input, app, window, control, focus, draft, frame, countdown, scope, intent, conversation, unreadable, differentText, originWindow
            package var message: String {
                switch self {
                case .input: "Input interrupted approval. The action didn’t run."
                case .app, .window: "The active app or window changed. The action didn’t run."
                case .control: "I couldn’t verify the same control after approval. The action didn’t run."
                case .focus: "Focus changed during approval. The action didn’t run."
                case .countdown: "The send countdown was unavailable or interrupted. I kept the draft. Nothing was sent."
                case .scope: "I couldn’t verify the window. In the intended window, who should I send to and what should I say?"
                case .intent: "I kept the draft. What should I send, and to whom?"
                case .originWindow: "The draft matches, but I couldn’t verify the window where the request began. Nothing was sent."
                case .conversation: "The Codex conversation or editor doesn’t match the prepared draft. Nothing was sent."
                case .unreadable: "I couldn’t read the Codex editor and its Send control together. Nothing was sent."
                case .differentText: "The text in Codex differs from the prepared message. Nothing was sent."
                case .draft: "I couldn’t verify the same draft and recipient. Nothing was sent."
                case .frame: "The display changed during approval. The action didn’t run."
                }
            }
        }
    }

    package func review(_ act: Act, inspectMessage: Bool, expectedText:String? = nil, ask: @MainActor (String, Message?) async -> Bool) async -> Review {
        authorized = nil
        let ticket = executor.generation
        await reveal(act)
        if inspectMessage {
            guard let latest = frames.last, latest.id == act.frame_id, fresh(latest),
                  latest.front == front() else { return .invalidated(.frame) }
        }
        var (target, preview) = reviewSnapshot(act,inspectMessage:inspectMessage)
        // Electron can finish exposing the icon after the surrounding group.
        // Refresh once before review, never after a user decision or input.
        let assistant = expectedText != nil && (act.send?.kind == .assistant || act.send?.kind == .message)
        let missingIcon = preview == nil && executor.usesDesktop && reviewPoint(act) != nil
            && NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.openai.codex"
        if inspectMessage, act.review == .routine_send,
           missingIcon || (assistant && preview?.payload != expectedText) {
            try? await Task.sleep(for:.milliseconds(50))
            guard executor.generation == ticket, executor.stopReason == nil, !Task.isCancelled else {
                return .invalidated(.input)
            }
            guard let latest = frames.last, latest.id == act.frame_id, fresh(latest),
                  latest.front == front() else { return .invalidated(.frame) }
            (target,preview) = reviewSnapshot(act,inspectMessage:true)
        }
        // Losing a message field is a reason to inspect the new screen.
        // A generic approval cannot recover the recipient or the draft.
        if inspectMessage, preview == nil, oneAction(act) {
            let routine = act.review == .routine_send
            if routine && assistant { return .invalidated(.unreadable) }
            if routine || (act.commands[0] == .key(["return"]) && messageField(nil)) {
                return .invalidated(.draft)
            }
            if let point = reviewPoint(act), let hit = targetAt(point),
               ["send","send message","steer","queue","发送","发送消息"].contains(hit.label.lowercased()) {
                return .invalidated(.draft)
            }
        }
        guard await ask(target.label,preview) else { return .declined }
        // The panel changed size during review. Move it out of the way before
        // asking Accessibility which control would receive the click.
        await reveal(act)
        guard executor.generation == ticket, executor.stopReason == nil, !Task.isCancelled else {
            return .invalidated(.input)
        }
        guard let frame = frames.first(where:{ $0.id == act.frame_id }), fresh(frame) else {
            return .invalidated(.frame)
        }
        let (current, currentMessage) = reviewSnapshot(act,inspectMessage:preview != nil)
        guard target.pid == current.pid, frame.front == current.pid else { return .invalidated(.app) }
        guard target.window == current.window else { return .invalidated(.window) }
        guard target.label == current.label, target.element == current.element else { return .invalidated(.control) }
        guard target.focused == current.focused else { return .invalidated(.focus) }
        if let preview {
            guard preview == currentMessage else { return .invalidated(.draft) }
            authorized = (act.frame_id, current, preview)
        }
        return .approved
    }

    public func approve(_ act: Act, ask: (String) async -> Bool) async -> Bool {
        await review(act,inspectMessage:false) { label,_ in await ask(label) } == .approved
    }

    public func approvalTarget(_ act: Act) -> ApprovalTarget {
        reviewSnapshot(act,inspectMessage:false).0
    }

    // Derive both halves from one AX lookup. A generic click followed by
    // a successful draft lookup used to start a timer that could never validate.
    private func reviewSnapshot(_ act:Act, inspectMessage:Bool) -> (ApprovalTarget,Message?) {
        let app = appName()
        let frame = frames.first { $0.id == act.frame_id }
        var hit: ClickTarget?
        var element: AXUIElement?
        if executor.usesDesktop, let frame, oneAction(act) {
            let point = submissionPoint(act,frame:frame)
            if point != nil || act.commands[0] == .key(["return"]),
               let submission = DesktopSafety.assistantSubmission(at:point) {
                let target = ApprovalTarget(label:submission.action + " in Codex?",pid:front(),
                                      window:point.map { NSWindow.windowNumber(at:Displays.toAppKit($0),belowWindowWithWindowNumber:0) },
                                      element:submission.button,focused:submission.field)
                let draft = Message(destination:"Codex",text:submission.text,assistant:true,
                                    editor:.init(submission.field,submission.window),attachments:DesktopSafety.attachmentLabels())
                return (target,inspectMessage && frames.last?.id == act.frame_id && frame.front == target.pid ? draft : nil)
            }
        }
        let current = focus()
        func describe(_ app: String, _ window: String, _ role: String, _ label: String) -> String {
            let kind = ["AXButton":"button", "AXTextField":"field", "AXTextArea":"text area",
                        "AXLink":"link", "AXMenuItem":"menu item"][role] ?? ""
            let control = (label.isEmpty ? "" : String(reflecting:label)) + (kind.isEmpty ? "" : " " + kind)
            return [control, window == app ? "" : window, app].filter { !$0.isEmpty }.joined(separator:" · ")
        }
        var destination = describe(app, current.window, current.role, current.label)
        var summary = [String]()
        for command in act.commands {
            switch command {
            case .click(let x, let y, let button, let count):
                if let frame {
                    let p = frame.mapping.toGlobal(Double(x), Double(y))
                    let point = CGPoint(x:p.x, y:p.y)
                    hit = targetAt(point)
                    element = executor.usesDesktop ? DesktopSafety.element(at: point) : nil
                }
                destination = hit.map { describe($0.app, $0.window, $0.role, $0.label) } ?? app
                let verb = button == .right ? (count == 2 ? "Double right-click" : "Right-click")
                                            : (count == 2 ? "Double-click" : "Click")
                summary.append("\(verb) \(destination) at (\(x), \(y))")
            case .key(let keys):
                let warning = keys.last == "return" ? " (may send)" : ""
                summary.append("Press " + keys.joined(separator:"+") + warning + " in " + destination)
            case .type(let text):
                let warning = Self.hasReturn(text) ? " (may send)" : ""
                summary.append("Type \(String(reflecting:text))\(warning) in \(destination)")
            case .openApp(let name): summary.append("Open " + name)
            case .scroll(let x,let y,let dx,let dy): summary.append("Scroll (\(dx), \(dy)) at (\(x), \(y))")
            case .wait(let ms): summary.append("Wait \(ms) ms")
            case nil: break
            }
        }
        let focus = executor.usesDesktop ? DesktopSafety.element(at:nil) : nil
        let target = ApprovalTarget(label: summary.joined(separator:",\nthen ") + "?",
                              pid:front(), window:hit?.windowID, element:element, focused:focus)
        let draft = inspectMessage ? message(act,inspectAssistant:false) : nil
        return (target,draft)
    }
}
