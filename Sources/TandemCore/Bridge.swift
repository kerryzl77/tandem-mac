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

    public init(id: String, mapping: Mapping, layout: [DisplayGeometry]) {
        self.id = id
        self.mapping = mapping
        self.layout = layout
    }
}

/// Keep frame metadata (not JPEGs). A ticket is taken at arrival, before
/// waiting for earlier batches. User input invalidates every waiting ticket.
/// Input stops for the user, a picture that is not on the list, a changed display layout and macOS
/// security. Everything else read here is shown on a card or reported as a fact.
@MainActor
public final class ToolBridge {
    public let executor: TandemInput.Executor
    public private(set) var lastClick: CGPoint?
    public var clearPointers: (([CGPoint]) -> Bool)?
    public var clearPointer: ((CGPoint) -> Bool)?
    private var frames: [FrameRecord] = []
    private let layout: () -> [DisplayGeometry]
    private let front: () -> pid_t?
    private let messageField: (CGPoint?) -> Bool    // Only for the text on a card.
    public typealias Focus = (role: String, label: String, window: String)
    private let focus: () -> Focus
    private let draft: () -> String?
    var readActivation: (CGPoint?, Bool) -> DesktopSafety.Activation
    var takesText: () -> Bool           // An ordinary text field has the keyboard.
    var readAttachments: () -> [DesktopSafety.Attachment]
    private let validate: (OSEvent) throws -> Void
    private let appName: () -> String
    private let targetAt: (CGPoint) -> ClickTarget?
    package var assistantComposer: ((CGPoint?) -> Message?)?
    // Only for the non-desktop event sink. Whether the field shows the typed text.
    package var insertionCheck: ((String) -> (@MainActor () -> Bool)?)?
    package var readEditor: (() -> DesktopSafety.EditorIdentity?)?      // Tests only.
    var readForm: () -> (to:DesktopSafety.Addressee, body:String)?
    package var onAttachment: ((String,AXUIElement?) -> Void)?
    // Codes only: the stage and the check that refused input.
    package enum CheckStage: String { case beforeCard = "before_card", afterCard = "after_card", dispatch, press = "at_press" }
    package var onRefusedCheck: ((CheckStage,String) -> Void)?
    // True only for a completed batch in which every type had a readback.
    package private(set) var verifiedEdit = false
    // One decision on a card runs these commands on this frame once.
    // Some callers supply their own confirmation without using review().
    private var usesLocalReview = false
    private struct Approval {
        let frame: FrameRecord
        let act: Act
        let generation: UInt64
        var begun: Begun?
        func covers(_ other: Act, _ frame: FrameRecord, _ generation: UInt64) -> Bool {
            self.frame == frame && self.generation == generation && act.isSame(as:other)
        }
    }
    // What an act had done when its card opened at a click behind open_app. None of it runs again after the Yes.
    private struct Begun { let act: Act, commands: Int, facts: [String]; var characters: Int }
    private var begun: Begun?
    private var authorized: Approval?
    package private(set) var reviewTarget: ApprovalTarget?
    private var clicked: ClickTarget?
    private var press: Int?         // Of the act that runs, see BatchResult.press.
    private var matched: Int?       // Of the newest act that ran without approval, see listedButton.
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
                draft: (() -> String?)? = nil,
                validate: @escaping (OSEvent) throws -> Void = { _ in }) {
        self.executor = executor
        self.readActivation = { point, useDefault in
            executor.usesDesktop ? DesktopSafety.activation(at:point,defaultButton:useDefault) : .init()
        }
        self.takesText = { executor.usesDesktop && DesktopSafety.takesText() }
        self.readForm = { executor.usesDesktop ? DesktopSafety.composeForm() : nil }
        self.readAttachments = { executor.usesDesktop ? DesktopSafety.attachments() : [] }
        self.draft = draft ?? { executor.usesDesktop ? DesktopSafety.draft() : nil }
        self.layout = layout
        self.front = front
        self.appName = appName ?? { executor.usesDesktop ? NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown" : "unknown" }
        self.targetAt = targetAt ?? { executor.usesDesktop ? DesktopSafety.clickTarget($0) : nil }
        self.messageField = messageField ?? { executor.usesDesktop && DesktopSafety.isComposer(at: $0) }
        self.focus = focus ?? { executor.usesDesktop ? DesktopSafety.focusedControl() : ("","","") }
        self.validate = validate
    }

    public func record(id: String, mapping: Mapping) {
        record(FrameRecord(id: id, mapping: mapping, layout: layout()))
    }

    public func record(_ frame: FrameRecord) {
        frames.removeAll { $0.id == frame.id }
        frames.append(frame)
        if frames.count > 1024 { frames.removeFirst() }
    }

    private func fresh(_ frame: FrameRecord) -> Bool {
        !frame.layout.isEmpty && frames.contains(frame) && layout() == frame.layout
    }
    // Whether the picture is unknown or the display layout differs from the picture's own.
    private func changed(_ frame: FrameRecord, _ stage: CheckStage) -> Bool {
        guard !fresh(frame) else { return false }
        onRefusedCheck?(stage,Review.Change.frame.rawValue)
        return true
    }
    private static func point(_ x: Int, _ y: Int, _ frame: FrameRecord) -> CGPoint {
        let p = frame.mapping.toGlobal(Double(x),Double(y))
        return CGPoint(x:p.x,y:p.y)
    }

    private static func hasReturn(_ text: String) -> Bool {
        text.unicodeScalars.contains { "\r\n\u{3}\u{2028}\u{2029}\u{85}".unicodeScalars.contains($0) }
    }

    private func literal(_ text: String) -> Bool {
        executor.usesDesktop && (text.count >= 96 || Self.hasReturn(text))
    }

    private static func waits(_ command: Command) -> Bool { if case .wait = command { return true }; return false }
    // Whether this command can press something. Of a click, only where it landed tells.
    private static func presses(_ command: Command) -> Bool {
        switch command {
        case .click: true
        case .key(let keys): ["return","enter","space"].contains(keys.last ?? "")
        case .type(let text): hasReturn(text)
        default: false
        }
    }
    private static func isReturn(_ command: Command) -> Bool {
        if case .key(let keys) = command { ["return","enter"].contains(keys.last ?? "") } else { false }
    }

    // A typed space or line break is a key press on the focused control, like those keys themselves. In a
    // text field a space is only a character.
    private func pressesSecurity(_ text: String) -> Bool {
        if Self.hasReturn(text) { return readActivation(nil,true).protected }
        return text.contains(" ") && !takesText() && readActivation(nil,false).protected
    }
    // A paste types no key. A click before the text moves the focus, so each key asks again.
    private func typesOnSecurity(_ text: String, clicked: Bool) -> Bool {
        !clicked && pressesSecurity(text) && !(literal(text) && DesktopSafety.editor(for:text) != nil)
    }

    // Whether an act counts as a send is the model's to declare, never read off a field, a button nearby or the
    // typed text. Two things open a card without that: a press on macOS security or a sign-in, which belongs to
    // the user, and, for now, a click on a button whose own name has one of a few words (SPEC 1.12). That card is
    // the ordinary five seconds. Only a declared payment or deletion asks Yes or No. Behind the open_app of another
    // app that name is read once the app is in front, just before the click.
    private func opensCard(_ commands: [Command], on frame: FrameRecord) -> Bool {
        var clicked = false
        // What follows the open_app of another app does not go to the one read here.
        return commands.enumerated().prefix { if case .openApp(let name) = $1 { inFront(name) } else { true } }.contains { index, command in
            switch command {
            case .click(let x,let y,_,_):
                clicked = true
                let point = Self.point(x,y,frame)
                if onSendButton(point) { matched = index; return true }
                return readActivation(point,false).protected
            case .key(let keys):
                let returns = keys.last == "return"
                return (returns || keys.last == "space") && readActivation(nil,returns).protected
            case .type(let text): return typesOnSecurity(text,clicked:clicked)
            default: return false
            }
        }
    }

    private func onSendButton(_ point: CGPoint) -> Bool {
        if executor.usesDesktop { return DesktopSafety.sendLike(point) }
        return targetAt(point).map { $0.role == "AXButton" && DesktopSafety.sendLikeLabel($0.label) } ?? false
    }

    // The command whose click opened this card because of its button's name. Nil for a declared act. The read is the
    // one that opened the card.
    package func listedButton(of act: Act) -> Int? { act.review == nil ? matched : nil }
    // During a review: the clicked button whose name has one of those words, also where the model called the act external
    // and named no message. For the history of sends only. One that deletes or pays sends no message.
    package var sendingButton: Int? { reviewDeletesOrPays ? nil : reviewTarget?.listed?.index }
    package var reviewDeletesOrPays: Bool {
        reviewTarget?.listed.flatMap { DesktopSafety.controlRisk($0.label) } == .paymentOrDeletion
    }

    private func inFront(_ name: String) -> Bool {
        appName().caseInsensitiveCompare(name) == .orderedSame || executor.isInFront(name)
    }

    private func validationError(_ commands: [Command]) -> String? {
        let invalid = "Invalid command batch"
        for command in commands {
            switch command {
            case .click(let x, let y, _, let count):
                guard (1...2).contains(count), x >= 0, y >= 0 else { return invalid }
            case .scroll(let x, let y, let dx, let dy):
                guard Int32(exactly: dx) != nil, Int32(exactly: dy) != nil, x >= 0, y >= 0 else { return invalid }
            case .key(let keys):
                guard let key = keys.last, !Keys.isModifier(key), Keys.supported(key),
                      keys.dropLast().allSatisfy(Keys.isModifier), Set(keys).count == keys.count else { return invalid }
            case .openApp(let name):
                guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !name.contains("/"), !name.contains(":") else { return invalid }
            case .wait(let ms): if !(0...5000).contains(ms) { return invalid }
            case .type: break
            }
        }
        return nil
    }

    public func run(_ act: Act, ticket: UInt64? = nil, confirmed: Bool = false) async -> BatchResult {
        let arrival = ticket ?? executor.generation
        // Reserve before waiting so another request cannot consume this review.
        let approval = confirmed ? authorized : nil
        authorized = nil
        begun = nil
        if busy { await withCheckedContinuation { queue.append($0) } }
        busy = true
        defer {
            if queue.isEmpty { busy = false } else { queue.removeFirst().resume() }
        }
        verifiedEdit = false
        lastClick = nil
        clicked = nil
        press = nil
        if !confirmed { matched = nil }
        let before = executor.postedCharacters
        var result = await perform(act, arrival: arrival, confirmed: confirmed, approval: approval)
        // The user acted. Pictures taken before that are out of date.
        if result.results.contains(.interrupted) { requireNewFrame() }
        result.posted_characters = executor.postedCharacters - before + (approval?.begun?.characters ?? 0)
        begun?.characters = executor.postedCharacters - before
        result.front_app = appName()
        if case .openApp(let requested)? = zip(act.commands,result.results).reversed().first(where:{ command, row in
               if case .openApp? = command { return row == .ok }
               return false
           })?.0, let opened = executor.openedApplication, !opened.isTerminated,
           let note = Self.launchNote(requested:requested, displayName:result.front_app,
                                      bundleID:opened.bundleIdentifier,
                                      opened:opened.processIdentifier, front:front()) {
            result.note = [note,result.note].compactMap { $0 }.joined(separator:" ")
        }
        result.click = clicked
        result.press = press
        result.ranBefore = approval?.begun?.commands ?? 0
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
    }

    // Reveal the actual element before reading its AX label, including
    // model-flagged commands that go directly to the approval sheet.
    private func reveal(_ act: Act) async {
        guard clearPointers != nil || clearPointer != nil,
              let frame = frames.first(where:{ $0.id == act.frame_id }), fresh(frame) else { return }
        // Revealing one target at a time can cover a point earlier in the same batch.
        var targets = [CGPoint]()
        for command in act.commands {
            switch command {
            case .click(let x,let y,_,_), .scroll(let x,let y,_,_):
                guard (0..<frame.mapping.shotW).contains(x), (0..<frame.mapping.shotH).contains(y) else { continue }
                targets.append(Self.point(x,y,frame))
            default: break
            }
        }
        guard !targets.isEmpty else { return }
        if let clearPointers {
            if clearPointers(targets) { try? await Task.sleep(for:.milliseconds(35)) }
        } else if let clearPointer {
            for point in targets where clearPointer(point) { try? await Task.sleep(for:.milliseconds(35)) }
        }
    }

    // A field can publish new text a moment after the keys. Read again. Never type again.
    private func settle(_ read: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<3 {
            if read() { return true }
            try? await Task.sleep(for:.milliseconds(25))
        }
        return read()
    }

    // What reached the field, for the result. The model decides what it means.
    private func typed(_ posted: Int, of text: String) -> String {
        "Posted \(posted) of \(text.count) characters. "
            + (draft().map { "The field now reads: " + String(reflecting:$0) } ?? "The field could not be read.")
    }

    private func perform(_ act: Act, arrival: UInt64, confirmed: Bool, approval: Approval?) async -> BatchResult {
        executor.sleptBeforePress = false       // Also for an act that ends below before its first command.
        let count = act.commands.count
        let begun = approval.flatMap { $0.act.isSame(as:act) ? $0.begun : nil }, done = begun?.commands ?? 0
        func all(_ row: CommandResult, _ note: String? = nil) -> BatchResult {
            BatchResult(Array(repeating:.ok,count:done) + Array(repeating: row, count: max(1, count) - done), note: note)
        }
        let commands = act.commands.compactMap { $0 }
        guard !act.frame_id.isEmpty, (1...3).contains(count), count == commands.count, act.review != .invalid
        else { return all(.invalid, "Invalid command batch") }
        if let reason = validationError(commands) { return all(.invalid, reason) }
        if executor.stopReason != nil || executor.generation != arrival || Task.isCancelled {
            return all(.interrupted, executor.stopReason)
        }
        guard let frame = frames.first(where: { $0.id == act.frame_id }), fresh(frame) else { return all(.stale) }
        guard commands.allSatisfy({
            switch $0 {
            case .click(let x,let y,_,_), .scroll(let x,let y,_,_): x < frame.mapping.shotW && y < frame.mapping.shotH
            default: true
            }
        }) else { return all(.invalid, "A point lies outside the picture.") }

        if !confirmed {
            if act.review != nil { return all(.confirm) }
            await reveal(act)
            if opensCard(commands,on:frame) { return all(.confirm) }
        } else if let approval {
            guard approval.covers(act,frame,arrival) else { return all(.stale) }
        } else {
            guard !usesLocalReview, !approvalTarget(act).securityApproval else { return all(.stale) }
        }

        var rows = Array(repeating:CommandResult.ok,count:done), facts = begun?.facts ?? []
        var requestedEdits = 0, readbacks = 0, pressed = false
        // The control that the click of an approved act landed on, nil if unknown, and whether that was a button known to send.
        var landed: String?, clickSends = false
        // A click into a text field only moves the keyboard there. It leads up to the send (SPEC 5.1). Where the target is
        // unknown, so does a click that text follows: an unreadable field blocks nothing (SPEC 5.2). Before a Return the
        // keyboard's place after the click tells. A press of a payment or deletion gets no such benefit.
        func textFollows(_ index: Int) -> Bool {
            if act.review != .explicit, case .type? = commands[(index + 1)...].first(where:{ !Self.waits($0) }) { true } else { false }
        }
        func leadsOn(_ index: Int) -> Bool {
            if let landed { return DesktopSafety.textRoles.contains(landed) }
            if textFollows(index) { return true }
            let rest = commands[(index + 1)...].filter { !Self.waits($0) }
            return !rest.isEmpty && (act.review != .explicit || !rest.contains(where:Self.presses)) && takesText()
        }
        // The key that ends the act, if it ends with one. A shortcut can send too.
        let lastKey = commands.lastIndex { !Self.waits($0) }.flatMap { if case .key = commands[$0] { $0 } else { nil } }
        defer { if confirmed { executor.approvedPressRan = true } }
        for (index,command) in commands.enumerated().dropFirst(done) {
            // Only now is the app that open_app opened in front, so only now can the button's own name be read.
            if !confirmed, case .click(let x,let y,_,_) = command,
               commands[..<index].contains(where:{ if case .openApp = $0 { true } else { false } }),
               (try? executor.check(arrival)) != nil, onSendButton(Self.point(x,y,frame)) {
                matched = index
                self.begun = Begun(act:act,commands:index,facts:facts,characters:0)
                return BatchResult(rows + Array(repeating:.confirm,count:count - index),note:facts.isEmpty ? nil : facts.joined(separator:" "))
            }
            if confirmed, pressed, !Self.waits(command) {
                facts.append("One card covers one press. The rest of the batch did not run.")
                if case .click? = press.map({ commands[$0] }), !clickSends, commands[index...].contains(where:Self.isReturn) {
                    press = nil
                    facts.append("The click was that press. It is not known to have reached a text field or a button that sends. The Return behind it did not run.")
                }
                return BatchResult(rows + Array(repeating:.skipped,count:count - rows.count),note:facts.joined(separator:" "))
            }
            let activations = executor.activations, characters = executor.postedCharacters
            // Runs are serial and nothing else drives the executor, so every press
            // from here to the end of this command belongs to this action.
            executor.approving = confirmed
            defer { executor.approving = false }
            var types = false, sends = true
            switch command {
            case .type: types = true
            case .openApp, .wait: sends = false
            case .click, .scroll, .key: break
            }
            var attachment: (String,AXUIElement?)?
            let check: @MainActor (OSEvent) throws -> Void = { event in
                // The answer to a card does not outlive the Mac's sleep. What is down still comes up.
                if confirmed, !self.executor.approvedPressRan, event.kind != .mouseUp, event.kind != .keyUp, self.executor.sleptSinceCard() {
                    self.executor.sleptBeforePress = true
                    throw InputFailure.unavailable("The Mac went to sleep before the press. The press did not run.")
                }
                try self.validate(event)
                let point = event.x.flatMap { x in event.y.map { CGPoint(x:x,y:$0) } }
                if event.kind == .mouseDown || event.kind == .keyDown || event.kind == .scroll {
                    guard !self.changed(frame,.press) else { throw InputFailure.stale }
                }
                let security = switch event.kind {
                case .mouseDown: self.readActivation(point,false).protected
                case .keyDown where types: self.pressesSecurity(event.text ?? "")
                case .keyDown where ["return","space"].contains(event.key ?? ""):
                    self.readActivation(nil,event.key == "return").protected
                default: false
                }
                if security {
                    self.onRefusedCheck?(.press,"security")
                    throw InputFailure.unavailable("macOS security approval belongs to the user. The press did not run.")
                }
                if event.kind == .mouseDown, let point {
                    self.clicked = self.targetAt(point)
                    if confirmed {
                        landed = self.executor.usesDesktop ? DesktopSafety.clickedRole(point) : self.clicked.flatMap {
                            (DesktopSafety.pressedRoles + DesktopSafety.textRoles).contains($0.role) ? $0.role : nil }
                        clickSends = commands[index...].contains(where:Self.isReturn) && self.onSendButton(point)
                    }
                    if self.executor.usesDesktop, let name = DesktopSafety.attachmentName(at:point) {
                        attachment = (name,DesktopSafety.activeWindow())
                    }
                }
            }
            do {
                if index > 0, act.multipleClicks, executor.usesDesktop { try await Task.sleep(for:.milliseconds(90)) }
                try executor.check(arrival)
                if sends, changed(frame,.dispatch) { throw InputFailure.stale }
                if case .type(let text) = command {
                    requestedEdits += 1
                    if executor.usesDesktop, !rows.isEmpty {
                        try await Task.sleep(for:.milliseconds(40))
                        try executor.check(arrival)
                    }
                    let readback = executor.usesDesktop
                        ? DesktopSafety.editor(for:text,allowSingleLine:!Self.hasReturn(text))?.inserted : insertionCheck?(text)
                    // Long text and paragraph breaks go in as a paste. A Return key could send them.
                    var pasted = false
                    if literal(text) {
                        pasted = try await executor.paste(text,mapping:frame.mapping,ticket:arrival,validate:check,
                                                          matches:{ readback?() == true })
                        guard pasted || !Self.hasReturn(text) else {
                            throw InputFailure.unavailable("The clipboard was busy. No text was inserted.")
                        }
                    }
                    if !pasted { try await executor.execute(command,mapping:frame.mapping,ticket:arrival,validate:check) }
                    if !text.isEmpty, readback != nil || executor.usesDesktop {
                        var shown = false
                        if let readback { shown = await settle(readback) }
                        if shown { readbacks += 1 }
                        else { facts.append(typed(executor.postedCharacters - characters,of:text)) }
                    }
                } else {
                    try await executor.execute(command,mapping:frame.mapping,ticket:arrival,validate:check)
                }
                if case .click(let x, let y, _, _) = command {
                    lastClick = Self.point(x,y,frame)
                    if let attachment { onAttachment?(attachment.0,attachment.1) }
                }
                rows.append(.ok)
                if confirmed, !pressed {
                    switch command {
                    case .click: pressed = !leadsOn(index)
                    case .key: pressed = Self.presses(command)
                    default: break
                    }
                    if pressed || lastKey == index { press = index }
                }
                if confirmed, pressed || commands[(index + 1)...].allSatisfy(Self.waits) { executor.approvedPressRan = true }
            } catch {
                let remaining = count - rows.count
                // The press went out and was cut off.
                if confirmed, !pressed, executor.activations != activations {
                    if case .click = command { if landed.map({ !DesktopSafety.textRoles.contains($0) }) ?? !textFollows(index) { press = index } }
                    else if case .key = command, Self.presses(command) || lastKey == index { press = index }
                }
                if case .type(let text) = command, executor.postedCharacters > characters {
                    facts.append(typed(executor.postedCharacters - characters,of:text))
                }
                func ended(_ rows: [CommandResult], _ note: String?) -> BatchResult {
                    let notes = [note].compactMap { $0 } + facts
                    return BatchResult(rows,note:notes.isEmpty ? nil : notes.joined(separator:" "))
                }
                if executor.sleptBeforePress {
                    // The model hears it when the Mac is awake, with the screen as it is then.
                    await executor.untilAwake(arrival)
                    let began = !rows.isEmpty || executor.postedCharacters > characters
                    return ended(rows + [began ? .failed : .skipped] + Array(repeating:.skipped,count:remaining - 1),String(describing:error))
                }
                if case InputFailure.stale = error {
                    // Part of this command is in the app, even before the first complete
                    // character has been counted.
                    if executor.activations != activations {
                        return ended(rows + [.failed] + Array(repeating:.stale,count:remaining - 1),
                                     "The display changed after input was posted.")
                    }
                    return ended(rows + Array(repeating: .stale, count: remaining),nil)
                }
                if error is CancellationError || error as? InputFailure == .interrupted {
                    return ended(rows + Array(repeating: .interrupted, count: remaining),
                                 executor.stopReason ?? "User input interrupted the batch.")
                }
                return ended(rows + [.failed] + Array(repeating: .skipped, count: remaining - 1),String(describing: error))
            }
        }
        verifiedEdit = requestedEdits > 0 && readbacks == requestedEdits
        return BatchResult(rows,note:facts.isEmpty ? nil : facts.joined(separator:" "))
    }
}

public enum DesktopSafety {
    static let textRoles = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"]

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
        let label = controlLabel(role:role,read:value)
        var target = ClickTarget(app: app, window: title.isEmpty ? "untitled" : title,
                                 role: role, label: label ?? "", windowID: number)
        target.ownerPID = row?[kCGWindowOwnerPID as String] as? pid_t
        return target
    }

    // Prefer the actual high-impact action over a decorative title. Never
    // treat the contents of an editable field as its action.
    static func controlLabel(role:String, read:(String)->String?) -> String? {
        var keys = [kAXTitleAttribute,kAXDescriptionAttribute]
        if !textRoles.contains(role) { keys += [kAXValueAttribute,kAXHelpAttribute] }
        let labels = keys.compactMap(read).filter { !$0.isEmpty }
        return strongestLabel(labels)
    }

    static func strongestLabel(_ labels:[String]) -> String? {
        let observed = labels.compactMap { label in controlRisk(label).map { ($0,label) } }
        return observed.max { $0.0 < $1.0 }?.1 ?? labels.first(where:sendLikeLabel) ?? labels.first
    }

    // A displayed shortcut is decoration only if it parses as a real chord.
    // Keep descriptive suffixes, which may change the action.
    static func actionName(_ label:String) -> String {
        let value = label.trimmingCharacters(in:.whitespacesAndNewlines)
        guard let start = value.lastIndex(of:"("), let end = value.lastIndex(of:")"), start < end
            else { return value }
        // Directional formatting can wrap an accelerator on a mixed-script
        // surface. Only peel matching wrappers around the parentheses. Keep
        // all action text, and bind the original label through mouse-down.
        var prefix = value[..<start]
        var suffix = value[value.index(after:end)...]
        while let opener = prefix.last, let closer = suffix.first {
            switch (opener,closer) {
            case ("\u{202A}"..."\u{202B}","\u{202C}"), ("\u{2066}"..."\u{2068}","\u{2069}"),
                 ("\u{200E}","\u{200E}"), ("\u{200F}","\u{200F}"), ("\u{061C}","\u{061C}"):
                prefix = prefix.dropLast()
                suffix = suffix.dropFirst()
            default: return value
            }
        }
        guard suffix.isEmpty else { return value }
        var shortcut = String(value[value.index(after:start)..<end])
        var modifiers = [String]()
        while let symbol = shortcut.first, let key = Keys.aliases[String(symbol)], Keys.isModifier(key) {
            modifiers.append(key)
            shortcut.removeFirst()
        }
        guard let keys = Keys.parseCombo((modifiers + [shortcut]).joined(separator:"+")),
              keys.count > 1, !destructiveShortcut(keys) else { return value }
        return prefix.trimmingCharacters(in:.whitespaces)
    }

    static func destructiveShortcut(_ keys:[String]) -> Bool {
        guard let key = keys.last else { return false }
        if key == "delete" || key == "forwarddelete" { return true }
        return (keys.contains("cmd") || keys.contains("rightcmd")) && (key == "w" || key == "q")
    }

    // Classify the observed control, never a request or the value of an
    // editable field. No risk classification can confer permission.
    enum ControlRisk: Int, Comparable {
        case other, paymentOrDeletion, security
        static func < (lhs:Self,rhs:Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    // Interpret the effect of the actual control independently of both
    // the proposal and the broad "might send" signal. These are vetoes.
    // Unknown actions still need their own authority from the session.
    static func controlRisk(_ label:String) -> ControlRisk? {
        let action = actionName(label).folding(options:[.caseInsensitive,.widthInsensitive,.diacriticInsensitive],
                                                locale:Locale(identifier:"en_US_POSIX"))
        let parts = action.split { !$0.isLetter }
        guard !parts.isEmpty else { return nil }
        // Access consent can be requested by ordinary web controls as
        // well as by the OS. A sharing command alone is not consent.
        for part in parts {
            switch part {
            case "allow", "authorize", "authorise", "approve", "grant", "consent", "authenticate",
                 "authorization", "authorisation", "login", "signin", "password", "passkey",
                 "permitir", "autorizar", "aprobar": return .security
            default: break
            }
        }
        for pair in zip(parts,parts.dropFirst()) {
            switch pair {
            case ("log","in"), ("sign","in"), ("connect","account"), ("link","account"),
                 ("access","account"), ("account","access"), ("iniciar","sesion"): return .security
            default: break
            }
        }
        if action.contains("授权") || action.contains("允许") || action.contains("登录") { return .security }

        // Financial commitments and destruction of data require a
        // positive decision. Compound controls retain their highest risk.
        for part in parts {
            switch part {
            case "pay", "payment", "payments", "purchase", "buy", "checkout", "donate", "donation",
                 "subscribe", "money", "funds", "pagar", "pago", "comprar", "donar", "suscribirse",
                 "delete", "deletion", "erase", "remove", "discard", "trash", "purge", "destroy",
                 "eliminar", "borrar", "papelera": return .paymentOrDeletion
            default: break
            }
        }
        if parts.first == "order" || (parts.contains("order") &&
            !Set(parts).isDisjoint(with:["place","confirm","submit","complete","finalize"])) {
            return .paymentOrDeletion
        }
        if action.contains("支付") || action.contains("删除") || action.contains("购买")
            || action.contains("付款") || action.contains("下单") || action.contains("清空")
            || action.contains("废纸篓") { return .paymentOrDeletion }
        // An unresolved transfer could cross a financial boundary.
        if parts.contains("transfer") { return .other }
        return nil
    }

    // The existing accessibility fallback also sees destructive controls.
    // Only a message action can supply a missing review classification.
    static func submissionLabel(_ label: String, includingPublic: Bool = false) -> Bool {
        // The model supplied no classification. Match a complete activation
        // label here. A partial risk match alone is never authority to send.
        let title = label.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        switch title {
        case "send", "send message", "steer", "queue", "reply", "发送", "发送消息", "回复": return true
        case "post", "comment", "评论": return includingPublic
        default: return false
        }
    }

    static func sendLikeLabel(_ label: String) -> Bool {
        label.range(of: #"(?i)\b(send|delete|pay|purchase|submit|steer|queue|post|publish|reply|comment)\b|发送|删除|支付|发布|回复|评论"#, options: .regularExpression) != nil
    }

    static func sendLikeControl(_ read: (String) -> String?) -> Bool {
        // Focusing an editor cannot submit it. The protected-receiver
        // check is separate and still applies to secure fields.
        guard !textRoles.contains(read(kAXRoleAttribute) ?? "") else { return false }
        for attribute in [kAXTitleAttribute, kAXDescriptionAttribute] {
            if let label = read(attribute), sendLikeLabel(label) { return true }
        }
        return read(kAXValueAttribute).map(sendLikeLabel) ?? false
    }
}

extension ToolBridge {
    // What a card shows about an action, as read when it opens. Nothing compares it later.
    public struct ApprovalTarget {
        public let label: String
        var hit: ClickTarget?
        var listed: (index: Int, label: String)?    // The clicked button that sendingButton is about.
        var editor: DesktopSafety.EditorIdentity?
        var button: AXUIElement?
        var action: String?
        var fieldRole = ""
        var fieldLabel: String?
        // A macOS security dialog or a password field.
        var securityApproval = false
        var addressedTo: String?
        // The recipient field beside this message, as read.
        package var to: DesktopSafety.Addressee?
        var value: String?
        var files: [String] = []
        var fileNames: [String] = []
    }

    // Optional evidence for the review. An absent preview is never a receipt.
    package struct Message: Equatable {
        package let destination: String
        package let destinationReliable: Bool
        package let text: String
        package let attachments: [String]
        package let assistant: Bool
        package let editor: DesktopSafety.EditorIdentity?
        package var payload: String { assistant ? DesktopSafety.assistantPayload(text) : text }
        package init(destination: String, text: String, assistant: Bool = false,
                     editor: DesktopSafety.EditorIdentity? = nil, attachments: [String] = [],
                     destinationReliable: Bool = true) {
            self.destinationReliable = destinationReliable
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

    package func reviewPoint(_ act: Act) -> CGPoint? {
        guard act.isSingleActivation, case .click(let x,let y,_,_) = act.commands[0],
              let frame = frames.first(where:{ $0.id == act.frame_id }) else { return nil }
        return Self.point(x,y,frame)
    }

    // A bare field description can name the field itself. Only an
    // addressed label supplies independent evidence of the recipient.
    static func address(_ label: String, app: String, window:String) -> (name:String, reliable:Bool) {
        guard let name = recipient(label,app:app) else { return (app,false) }
        let prefix = label.trimmingCharacters(in:.whitespacesAndNewlines).dropLast(name.count)
        let abbreviated = prefix.trimmingCharacters(in:.whitespaces).caseInsensitiveCompare("message") == .orderedSame
        // An addressed composer can live in a shared or untitled host.
        // Bare field-role descriptions identify parts of a form instead.
        let component = name.lowercased().split(whereSeparator: { !$0.isLetter })
        let structural = !component.isEmpty && component.allSatisfy {
            switch $0 {
            case "body", "subject", "content", "text", "input", "editor", "field", "area", "box", "entry": true
            default: false
            }
        }
        return (name,!abbreviated || !structural)
    }

    private func message(_ act: Act, target: ApprovalTarget, current: Focus, app: String) -> Message? {
        guard act.isSingleActivation else { return nil }
        let point = reviewPoint(act)
        if !executor.usesDesktop, let assistantComposer { return assistantComposer(point) }
        guard let text = target.value, !text.isEmpty else { return nil }
        let address = Self.address(current.label,app:app,window:current.window)
        guard !DesktopSafety.textRoles.contains(target.hit?.role ?? "") else { return nil }
        if target.button == nil {
            guard messageField(nil), !current.window.isEmpty,
                  !executor.usesDesktop || DesktopSafety.belongsToDraft(point) else { return nil }
            if point != nil {
                guard let hit = target.hit, hit.app == app, hit.window == current.window,
                      hit.role == "AXButton", act.declaresSubmission || observedSubmission(hit.label, for:act)
                      else { return nil }
            }
        }
        return Message(destination:address.name,text:text,assistant:act.send?.kind == .assistant,
                       editor:target.editor,attachments:target.files,destinationReliable:address.reliable)
    }

    package enum Review: Equatable {
        case approved, declined, invalidated(Change)
        package enum Change: String {
            case input, frame, authority, countdown
            package var message: String {
                switch self {
                case .input: "User input arrived. The action didn’t run."
                case .frame: "The display changed or the picture is out of date. The action didn’t run."
                case .authority: "macOS security approval belongs to the user. The action didn’t run."
                case .countdown: "The countdown was unavailable or interrupted. The action didn’t run."
                }
            }
        }
    }

    package var reviewObservedRecipient: String? { reviewTarget?.addressedTo }
    package var reviewSecurityApproval: Bool { reviewTarget?.securityApproval == true }
    package var reviewShownRecipient: String? { reviewTarget?.to.flatMap { $0.shown.isEmpty ? nil : $0.shown } }
    package var reviewFieldLabel: String? { reviewTarget?.fieldLabel }
    package var reviewFileNames: [String] { reviewTarget?.fileNames ?? [] }
    package var reviewFiles: [String] { reviewTarget?.files ?? [] }

    // Whether the card describes a message. For display only.
    private func observedSubmission(_ label:String, for act:Act) -> Bool {
        let action = DesktopSafety.actionName(label)
        if act.review == .countdown { return DesktopSafety.sendLikeLabel(action) }
        return DesktopSafety.submissionLabel(action)
    }

    package func isSubmission(_ act: Act) -> Bool {
        guard act.isSingleActivation, act.review != .invalid else { return false }
        let target = reviewTarget ?? approvalTarget(act)
        guard !DesktopSafety.textRoles.contains(target.hit?.role ?? "") else { return false }
        if act.isOrdinarySubmission { return true }
        guard act.send == nil, act.review != .explicit else { return false }
        func submits(_ label:String) -> Bool {
            observedSubmission(label, for:act)
        }
        switch act.commands.first {
        case .click: return target.hit.map { submits($0.label) } == true || (act.review == .countdown && target.button != nil)
        case .key:
            if target.fieldRole == "AXButton" { return submits(target.fieldLabel ?? "") }
            if let action = target.action { return submits(action) }
            return messageField(nil)
        default: return false
        }
    }

    package func review(_ act: Act, inspectMessage: Bool, ask: @MainActor (String, Message?) async -> Bool) async -> Review {
        usesLocalReview = true
        authorized = nil
        let begun = begun.flatMap { $0.act.isSame(as:act) ? $0 : nil }
        self.begun = nil
        guard let frame = frames.first(where:{ $0.id == act.frame_id }) else { return .invalidated(.frame) }
        let ticket = executor.generation
        func lost(_ stage: CheckStage) -> Review.Change? {
            if executor.generation != ticket || executor.stopReason != nil || Task.isCancelled { return .input }
            return changed(frame,stage) ? .frame : nil
        }
        await reveal(act)
        if let change = lost(.beforeCard) { return .invalidated(change) }
        let (target, preview) = reviewSnapshot(act,inspectMessage:inspectMessage)
        if target.securityApproval && !inspectMessage { return .invalidated(.authority) }
        guard !executor.reviewingAction else { return .invalidated(.input) }
        reviewTarget = target
        executor.reviewingAction = true
        let accepted = await ask(target.label,preview)
        executor.reviewingAction = false
        reviewTarget = nil
        guard !target.securityApproval else { return .invalidated(.authority) }
        guard accepted else { return .declined }
        // The panel changed size during review. Move it out of the way of the press.
        await reveal(act)
        if let change = lost(.afterCard) { return .invalidated(change) }
        authorized = Approval(frame:frame,act:act,generation:ticket,begun:begun)
        return .approved
    }

    public func approve(_ act: Act, ask: (String) async -> Bool) async -> Bool {
        await review(act,inspectMessage:false) { label,_ in await ask(label) } == .approved
    }

    public func approvalTarget(_ act: Act) -> ApprovalTarget {
        reviewSnapshot(act,inspectMessage:false).0
    }

    private func reviewSnapshot(_ act:Act, inspectMessage:Bool) -> (ApprovalTarget,Message?) {
        let app = appName()
        let frame = frames.first { $0.id == act.frame_id }
        var hit: ClickTarget?
        let current = focus()
        func describe(_ app: String, _ window: String, _ role: String, _ label: String) -> String {
            let kind = ["AXButton":"button", "AXTextField":"field", "AXTextArea":"text area",
                        "AXLink":"link", "AXMenuItem":"menu item"][role] ?? ""
            let control = (label.isEmpty ? "" : String(reflecting:label)) + (kind.isEmpty ? "" : " " + kind)
            return [control, window == app ? "" : window, app].filter { !$0.isEmpty }.joined(separator:" · ")
        }
        var destination = describe(app, current.window, current.role, current.label)
        var summary = [String]()
        var receiving = DesktopSafety.Activation()
        var opened: String?     // From here on, what is on the screen now is not what gets the input.
        var listed: (index: Int, label: String)?
        for (index,command) in act.commands.enumerated() {
            switch command {
            case .click(let x, let y, let button, let count):
                if opened == nil, let frame {
                    let point = Self.point(x,y,frame)
                    hit = targetAt(point)
                    let read = readActivation(point,false)
                    if listed == nil, index == listedButton(of:act) || inspectMessage && act.review == .countdown && onSendButton(point) {
                        listed = (index,read.label ?? hit?.label ?? "")     // Of the button, also where the point is on its icon.
                    }
                    receiving = .init(window:read.window,control:read.control,label:read.label,protected:read.protected || receiving.protected)
                }
                destination = opened ?? hit.map { describe($0.app, $0.window, $0.role, $0.label) } ?? app
                let verb = button == .right ? (count == 2 ? "Double right-click" : "Right-click")
                                            : (count == 2 ? "Double-click" : "Click")
                summary.append("\(verb) \(destination) at (\(x), \(y))")
            case .key(let keys):
                if opened == nil {
                    let read = readActivation(nil,keys.last == "return")
                    receiving = .init(window:read.window,control:read.control,label:read.label,protected:read.protected || receiving.protected)
                }
                let warning = keys.last == "return" ? " (may send)" : ""
                summary.append("Press " + keys.joined(separator:"+") + warning + " in " + destination)
            case .type(let text):
                if opened == nil, typesOnSecurity(text,clicked:hit != nil) { receiving.protected = true }
                let warning = Self.hasReturn(text) ? " (may send)" : ""
                summary.append("Type \(String(reflecting:text))\(warning) in \(destination)")
            case .openApp(let name):
                summary.append("Open " + name)
                if !inFront(name) { opened = name; destination = name }
            case .scroll(let x,let y,let dx,let dy): summary.append("Scroll (\(dx), \(dy)) at (\(x), \(y))")
            case .wait(let ms): summary.append("Wait \(ms) ms")
            case nil: break
            }
        }
        if let action = receiving.label, !action.isEmpty, action != hit?.label {
            summary.append("Control " + String(reflecting:action))
        }
        var target = ApprovalTarget(label: summary.joined(separator:",\nthen ") + "?")
        target.hit = hit
        target.listed = listed
        target.securityApproval = receiving.protected
        guard act.isSingleActivation else { return (target,nil) }
        let focus = executor.usesDesktop ? DesktopSafety.element(at:nil) : nil
        target.fieldRole = current.role
        target.fieldLabel = current.label.isEmpty ? nil : current.label
        if executor.usesDesktop, let focus {
            target.editor = .init(focus)
            if let pair = DesktopSafety.submission(at:reviewPoint(act)), pair.field == focus {
                target.button = pair.button
                target.action = pair.action
            }
        }
        if let readEditor { target.editor = readEditor() }
        if inspectMessage || act.declaresSubmission {
            if ["AXTextArea","AXTextField"].contains(current.role) {
                if let focus, target.button != nil || act.declaresSubmission {
                    target.value = DesktopSafety.reviewText(focus)
                } else { target.value = draft() }
            }
            let attachments = readAttachments()
            target.files = attachments.map(\.label)
            target.fileNames = attachments.compactMap(\.fileName)
        }
        // A readable recipient can survive a missing body, including
        // attachment-only messages. Do not infer it from the window title.
        if !DesktopSafety.textRoles.contains(hit?.role ?? ""),
           DesktopSafety.textRoles.contains(current.role), act.declaresSubmission || messageField(nil),
           hit == nil || (hit?.app == app && hit?.window == current.window) {
            let address = Self.address(current.label,app:app,window:current.window)
            if address.reliable { target.addressedTo = address.name }
            else if act.declaresSubmission {
                target.to = readForm()?.to
            }
        }
        let preview = inspectMessage ? message(act,target:target,current:current,app:app) : nil
        return (target,preview)
    }
}
