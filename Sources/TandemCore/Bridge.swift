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
    private let sendLike: (CGPoint) -> Bool
    private let validate: (OSEvent) throws -> Void
    private let appName: () -> String
    private let targetAt: (CGPoint) -> ClickTarget?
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
                sendLike: @escaping (CGPoint) -> Bool = DesktopSafety.sendLike,
                validate: @escaping (OSEvent) throws -> Void = { _ in }) {
        self.executor = executor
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

    private func activationRisk(key: String?, text: String? = nil, destination: CGPoint? = nil) -> String? {
        let returns = key == "return" || Self.hasReturn(text ?? "")
        guard returns || key == "space" || text?.contains(" ") == true else { return nil }
        let control = focus()
        if control.role == "AXButton", DesktopSafety.sendLikeLabel(control.label) {
            return "Key may activate \(control.label)."
        }
        if returns && (messageField(nil) || (destination != nil && messageField(destination))) {
            return "Return may send a message."
        }
        return nil
    }

    private func validationError(_ commands: [Command]) -> String? {
        let invalid = "Invalid command batch"
        var clicked = false
        for (index, command) in commands.enumerated() {
            let last = index == commands.count - 1
            let onlyWaitsFollow = commands.dropFirst(index + 1).allSatisfy {
                if case .wait = $0 { return true }
                return false
            }
            switch command {
            case .click(let x, let y, _, let count):
                guard !clicked, (1...2).contains(count), x >= 0, y >= 0 else { return invalid }
                clicked = true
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
        result.click = clicked
        return result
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

    private func perform(_ act: Act, arrival: UInt64, confirmed: Bool) async -> BatchResult {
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

        // Inspect both the current focus and a prospective field before any
        // prefix (e.g. type + return) can be posted. Never replay a prefix.
        var destination: CGPoint?
        for (index, command) in commands.enumerated() {
            switch command {
            case .click(let x, let y, _, _), .scroll(let x, let y, _, _):
                guard x < frame.mapping.shotW, y < frame.mapping.shotH else { return all(.invalid) }
                let p = frame.mapping.toGlobal(Double(x), Double(y))
                if case .click = command { destination = CGPoint(x:p.x, y:p.y) }
                if case .click = command, sendLike(CGPoint(x: p.x, y: p.y)) {
                    guard index == count - 1 else { return all(.invalid) }
                    if confirmed { continue }
                    return all(.confirm, "Confirm the action before running this batch.")
                }
            case .key(let chord) where !confirmed:
                if let risk = activationRisk(key:chord.last, destination:destination) { return all(.confirm, risk) }
            case .type(let text) where !confirmed:
                if let risk = activationRisk(key:nil, text:text, destination:destination) { return all(.confirm, risk) }
            default: break
            }
        }

        var rows: [CommandResult] = []
        for command in commands {
            do {
                try executor.check(arrival)
                guard fresh(frame) else { throw InputFailure.stale }
                if case .type = command {
                    guard let pid = frame.front, pid == front() else { throw InputFailure.stale }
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
                    if event.kind == .mouseDown, let x = event.x, let y = event.y {
                        self.clicked = self.targetAt(CGPoint(x: x, y: y))
                    }
                }
                if case .click(let x, let y, _, _) = command {
                    let p = frame.mapping.toGlobal(Double(x), Double(y))
                    lastClick = CGPoint(x: p.x, y: p.y)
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
    static func textFocused() -> Bool {
        var focus: CFTypeRef?, role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString,
                                            &focus) == .success, let focus,
              CFGetTypeID(focus) == AXUIElementGetTypeID(),
              AXUIElementCopyAttributeValue(focus as! AXUIElement, kAXRoleAttribute as CFString, &role) == .success
        else { return false }
        return ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"].contains(role as? String ?? "")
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
        label.range(of: #"(?i)\b(send|delete|pay|purchase|submit)\b|发送|删除|支付"#, options: .regularExpression) != nil
    }

    /// Inspect the local accessibility tree. A remote call cannot declare
    /// its own target safe. The app can supply a stricter policy.
    public static func sendLike(_ point: CGPoint) -> Bool {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y),
                                               &element) == .success, let element else { return false }
        for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
               let label = value as? String,
               sendLikeLabel(label) {
                return true
            }
        }
        return false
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

    public func approve(_ act: Act, ask: (String) async -> Bool) async -> Bool {
        let ticket = executor.generation
        await reveal(act)
        let target = approvalTarget(act)
        guard await ask(target.label), executor.generation == ticket, executor.stopReason == nil else { return false }
        return target == approvalTarget(act)
    }

    public func approvalTarget(_ act: Act) -> ApprovalTarget {
        let app = appName()
        let frame = frames.first { $0.id == act.frame_id }
        var hit: ClickTarget?
        var element: AXUIElement?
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
        return ApprovalTarget(label: summary.joined(separator:",\nthen ") + "?",
                              pid:front(), window:hit?.windowID, element:element, focused:focus)
    }
}
