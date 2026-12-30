import AppKit

extension DesktopSafety {
    // Bind a "this window" instruction to an AX identity, never a reusable title.
    @MainActor package static func activeWindow() -> AXUIElement? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let app = AXUIElementCreateApplication(pid)
        // A nonactivating panel can leave AXFocusedWindow temporarily empty.
        // Recover from the focused editor in that same app, never a title or
        // the first window on a display.
        if let window = app.child("AXFocusedWindow") { return window }
        guard let editor = app.child("AXFocusedUIElement"),
              ["AXTextArea","AXTextField"].contains(editor.string("AXRole")),
              let window = editor.child("AXWindow") else { return nil }
        var owner: pid_t = 0
        guard AXUIElementGetPid(window,&owner) == .success, owner == pid,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        return window
    }

    @MainActor static func element(at point: CGPoint?) -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        if let point {
            var hit: AXUIElement?
            AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit)
            return hit
        }
        let focused = system.child("AXFocusedUIElement")
        // A nonactivating panel may temporarily appear as the system focus.
        // Inspect the app that will actually receive a posted key as well.
        if focused == nil || focused?.string("AXRole") == "AXWindow" {
            if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                return AXUIElementCreateApplication(pid).child("AXFocusedUIElement") ?? focused
            }
        }
        return focused
    }

    // Describe the destination without reading text field contents.
    @MainActor static func focusedControl() -> (role: String, label: String, window: String) {
        guard let field = element(at:nil) else { return ("", "", "") }
        let role = field.string("AXRole")
        var attributes = ["AXTitle","AXDescription","AXPlaceholderValue","AXHelp"]
        if role == "AXButton" { attributes.append("AXValue") }
        let labels = attributes.map(field.string).filter { !$0.isEmpty }
        let label = labels.first(where:sendLikeLabel) ?? labels.first ?? ""
        return (role, label, field.child("AXWindow")?.string("AXTitle") ?? "")
    }

    // A title can be shared by several windows. Only use a timed click when
    // the addressed field and button belong to one unambiguous control group.
    @MainActor static func belongsToDraft(_ point: CGPoint?) -> Bool {
        guard let field = element(at:nil), let window = activeWindow(),
              field.child("AXWindow") == window else { return false }
        guard let point else { return true }
        guard let button = element(at:point), button.child("AXWindow") == window,
              let parent = field.child("AXParent"), button.child("AXParent") == parent else { return false }
        let controls = composerControls(parent.children,role:{ $0.string("AXRole") },children:{ $0.children })
        return unambiguous(controls, field:field, button:button,
                           role:{ $0.string("AXRole") }, label:{ $0.labels })
    }

    // An AppKit button may be listed by its AXUnknown cell while a
    // hit test returns the AXButton inside it. Preserve all peers, including
    // additional Send buttons or editors that would disqualify a countdown.
    static func composerControls<Element>(_ siblings: [Element], role:(Element)->String,
                                          children:(Element)->[Element]) -> [Element] {
        siblings.flatMap { control -> [Element] in
            guard ["AXUnknown","AXGroup"].contains(role(control)) else { return [control] }
            let nested = children(control)
            return nested.isEmpty ? [control] : nested
        }
    }

    static func unambiguous<Element: Equatable>(_ siblings: [Element], field: Element, button: Element,
                                               role: (Element) -> String, label: (Element) -> String) -> Bool {
        // A long list of static labels says nothing about ambiguity. Check
        // every sibling so a second editor at the end still vetoes a timer.
        guard siblings.contains(field), siblings.contains(button) else { return false }
        for other in siblings where other != field && other != button {
            switch role(other) {
            case "", "AXTextField", "AXTextArea": return false
            case "AXButton" where sendLikeLabel(label(other)): return false
            default: continue
            }
        }
        return true
    }

    // Keep the attachment label local. A button click alone cannot prove
    // the file is still attached when the countdown ends.
    @MainActor static func attachmentLabels() -> [String] {
        guard let parent = element(at:nil)?.child("AXParent") else { return [] }
        let peers = parent.children + (parent.child("AXParent")?.children ?? [])
        return peers.compactMap { item in
            switch item.string("AXRole") {
            case "AXStaticText":
                let value = item.string("AXValue").trimmingCharacters(in:.whitespacesAndNewlines)
                return value.lowercased().hasPrefix("attached ") ? value : nil
            case "AXButton", "AXImage", "AXGroup":
                let label = item.string("AXDescription")
                // Treat a removable file chip as attached even in an app
                // that does not expose a separate attachment summary.
                guard label.range(of:#"(?i)^(?:remove attachment|remove file|attached file)\b"#,
                                  options:.regularExpression) != nil else { return nil }
                return label
            default: return nil
            }
        }
    }

    @MainActor static func attachmentName(at point: CGPoint) -> String? {
        guard let button = element(at:point), button.string("AXRole") == "AXButton" else { return nil }
        for label in [button.string("AXDescription"),button.string("AXTitle")] {
            if label.lowercased().hasPrefix("attach ") {
                return String(label.dropFirst(7)).trimmingCharacters(in:.whitespaces)
            }
        }
        return nil
    }

    // Only read a draft for a requested message review. Never serialize it.
    @MainActor static func draft() -> String? {
        guard let field = element(at:nil), ["AXTextArea","AXTextField"].contains(field.string("AXRole")),
              field.string("AXSubrole") != "AXSecureTextField",
              field.attr("AXProtectedContent") as? Bool != true,
              isComposer(at:nil) else { return nil }
        return field.attr("AXValue") as? String
    }

    static func composer(role: String, metadata: String, sendNearby: Bool) -> Bool {
        guard ["AXTextField","AXTextArea","AXComboBox"].contains(role) else { return false }
        return sendNearby || metadata.range(of: #"(?i)\b(message|chat|reply|compose|recipient)\b|消息|回复|聊天"#,
                                             options:.regularExpression) != nil
    }

    @MainActor package static func isComposer(at point: CGPoint?) -> Bool {
        guard let field = element(at:point) else { return false }
        let role = field.string("AXRole")
        let metadata = field.labels
        if composer(role:role, metadata:metadata, sendNearby:false) { return true }
        guard composer(role:role, metadata:"", sendNearby:true) else { return false }
        var container = field.child("AXParent")
        for _ in 0..<3 {
            guard let group = container else { break }
            var queue = Array(group.children.prefix(30))
            for _ in 0..<48 {
                guard !queue.isEmpty else { break }
                let child = queue.removeFirst()
                if child == field { continue }
                let kind = child.string("AXRole")
                if kind == "AXButton", child.labels.range(of:#"(?i)\bsend\b|发送"#, options:.regularExpression) != nil {
                    return true
                }
                if ["AXGroup","AXToolbar","AXSplitGroup"].contains(kind) {
                    queue.append(contentsOf:child.children.prefix(12))
                }
            }
            if group.string("AXRole") == "AXWindow" { break }
            container = group.child("AXParent")
        }
        return false
    }
}

private extension AXUIElement {
    func attr(_ key: String) -> CFTypeRef? {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(self, key as CFString, &v)
        return v
    }
    func child(_ key: String) -> AXUIElement? {
        guard let raw = attr(key), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }
    var children: [AXUIElement] { attr("AXChildren") as? [AXUIElement] ?? [] }
    func string(_ key: String) -> String { attr(key) as? String ?? "" }
    var labels: String {
        ["AXTitle","AXDescription","AXPlaceholderValue","AXHelp","AXIdentifier"].map(string).joined(separator:" ")
    }
}

extension DesktopSafety {
    /// Electron may hit-test the web area or its decorative image instead of
    /// the button. Start inside the active editor and resolve the actual
    /// sibling at that point. The window and button stay local to this review.
    struct Submission {
        let field: AXUIElement
        let button: AXUIElement
        let window: AXUIElement
        let action: String
        let text: String
    }

    // Electron may nest the toolbar separately from its editable paragraph.
    // Walk only local layout groups. Never search the conversation or window.
    static func submissionControl<Element:Equatable>(
        field:Element, parent:(Element)->Element?, children:(Element)->[Element],
        role:(Element)->String, action:(Element)->String?
    ) -> (Element,String)? {
        var node = field
        for _ in 0..<4 {
            guard let group = parent(node), group != node,
                  ["AXGroup","AXUnknown","AXScrollArea"].contains(role(group)) else { return nil }
            var pending = children(group)
            var editors = [Element](), sends = [(Element,String)]()
            var visited = 0
            while let item = pending.popLast() {
                visited += 1
                guard visited <= 128 else { return nil }
                switch role(item) {
                case "AXTextField","AXTextArea": editors.append(item)
                case "AXButton":
                    if let name = action(item) { sends.append((item,name)) }
                case "AXGroup","AXUnknown","AXScrollArea","AXToolbar": pending += children(item)
                default: break
                }
            }
            guard editors == [field], sends.count <= 1 else { return nil }
            if let button = sends.first { return button }
            node = group
        }
        return nil
    }

    // Chromium may expose a containing layout group on the first hit test
    // while the accessibility tree materializes. Only the actual button
    // or a descendant can receive the submission.
    static func hitsButton<Element:Equatable>(_ button:Element, hit:()->Element?,
                                              parent:(Element)->Element?, role:(Element)->String) -> Bool {
        for attempt in 0...1 {
            guard let item = hit() else { return false }
            var node = item
            for _ in 0..<12 {
                if node == button { return true }
                guard role(node) != "AXButton", let up = parent(node), up != node else { break }
                node = up
            }
            if attempt == 0 && role(item) != "AXGroup" { return false }
        }
        return false
    }

    // The Codex accessibility value can add LF between a separating
    // space and an inline URL. Project only that boundary for comparison.
    // Raw AX text must still remain unchanged through activation.
    static func assistantPayload(_ value:String) -> String {
        guard value.contains(" \n") else { return value }
        return value.replacingOccurrences(of:" \nhttps://",with:" https://")
                    .replacingOccurrences(of:" \nhttp://",with:" http://")
    }

    package static func matchesAssistantText(_ value:String, _ expected:String?) -> Bool {
        guard let expected else { return false }
        return value == expected || assistantPayload(value) == expected
    }

    // Read the same representation at insertion and review. If AXValue lags,
    // only accept a complete range covering the reported UTF-16 length.
    static func editorText(value:String?, count:Int?, read:(Int) -> String?) -> String? {
        guard let count, count != value?.utf16.count else { return value }
        guard count > 0, let whole = read(count), whole.utf16.count == count else { return nil }
        return whole
    }

    @MainActor private static func editorText(_ field:AXUIElement) -> String? {
        editorText(value:field.attr("AXValue") as? String,count:field.attr("AXNumberOfCharacters") as? Int) { count in
            var range = CFRange(location:0,length:count)
            var whole: CFTypeRef?
            guard let parameter = AXValueCreate(.cfRange,&range),
                  AXUIElementCopyParameterizedAttributeValue(field,"AXStringForRange" as CFString,
                                                               parameter,&whole) == .success else { return nil }
            return whole as? String
        }
    }

    @MainActor static func assistantSubmission(at point: CGPoint?) -> Submission? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.openai.codex",
              let window = activeWindow(),
              let field = AXUIElementCreateApplication(app.processIdentifier).child("AXFocusedUIElement"),
              field.string("AXRole") == "AXTextArea", field.child("AXWindow") == window,
              field.string("AXSubrole") != "AXSecureTextField", field.attr("AXProtectedContent") as? Bool != true,
              let text = editorText(field),
              !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return nil }
        guard let (button,action) = submissionControl(field:field,
            parent:{ $0.child("AXParent") }, children:{ $0.children }, role:{ $0.string("AXRole") },
            action:{ child in
                [child.string("AXDescription"), child.string("AXTitle")].first {
                    ["Send","Send message","Steer","Queue","发送","发送消息"].contains($0)
                }
            }), button.child("AXWindow") == window,
            button.attr("AXEnabled") as? Bool == true else { return nil }
        if let point {
            var origin = CGPoint.zero, size = CGSize.zero
            guard let pos = button.attr("AXPosition"), let extent = button.attr("AXSize"),
                  CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID(),
                  AXValueGetValue(pos as! AXValue,.cgPoint,&origin), AXValueGetValue(extent as! AXValue,.cgSize,&size),
                  CGRect(origin:origin,size:size).contains(point),
                  hitsButton(button,hit:{
                      guard let hit = element(at:point), hit.child("AXWindow") == window else { return nil }
                      return hit
                  },parent:{ $0.child("AXParent") },role:{ $0.string("AXRole") }) else { return nil }
        }
        return Submission(field:field,button:button,window:window,action:action,text:text)
    }
}

extension DesktopSafety {
    // Local binding only. Electron can reuse a host window across conversations.
    package struct EditorIdentity: Equatable {
        let field: AXUIElement
        let window: AXUIElement
        package let title: String
        let document: String
        init(field:AXUIElement, window:AXUIElement, title:String, document:String) {
            self.field = field
            self.window = window
            self.title = title
            self.document = document
        }
        init(_ field:AXUIElement, _ window:AXUIElement) {
            self.field = field
            self.window = window
            title = window.string("AXTitle")
            document = window.string("AXDocument")
        }
    }
    struct Editor {
        let identity: EditorIdentity
        let original: String
        let expected: String
        let replacesAll: Bool
        let current: @MainActor () -> Bool
        let inserted: @MainActor () -> Bool
    }

    static func plannedEdit(_ original: String, selection: NSRange, text: String, codex: Bool)
        -> (expected: String, replacesAll: Bool)? {
        guard let indices = Range(selection,in:original) else { return nil }
        // An empty Electron paragraph exposes one whitespace character before
        // the first keystroke. Insertion replaces that placeholder. Keep the
        // original for the preflight and compare the result without trimming.
        if codex, selection == NSRange(location:0,length:0), original.utf16.count == 1,
           original.first?.isWhitespace == true {
            return (text,true)
        }
        return (original.replacingCharacters(in:indices,with:text), selection.length == original.utf16.count)
    }

    @MainActor static func editor(for text: String, allowSingleLine: Bool = false) -> Editor? {
        guard let app = NSWorkspace.shared.frontmostApplication, let window = activeWindow(),
              let field = element(at:nil), field.child("AXWindow") == window,
              field.string("AXRole") == "AXTextArea" || (allowSingleLine && field.string("AXRole") == "AXTextField"),
              field.string("AXSubrole") != "AXSecureTextField",
              field.attr("AXProtectedContent") as? Bool != true else { return nil }
        func contents() -> String? {
            app.bundleIdentifier == "com.openai.codex" ? editorText(field) : field.attr("AXValue") as? String
        }
        guard let original = contents() else { return nil }
        func selection() -> CFRange? {
            guard let raw = field.attr("AXSelectedTextRange"), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            var range = CFRange()
            return AXValueGetValue(raw as! AXValue,.cfRange,&range) ? range : nil
        }
        let range = selection() ?? CFRange(location:0,length:0)
        guard original.isEmpty || selection() != nil,
              let plan = plannedEdit(original, selection:NSRange(location:range.location,length:range.length),
                                     text:text, codex:app.bundleIdentifier == "com.openai.codex") else { return nil }
        let expected = plan.expected
        func focused() -> Bool {
            app.isActive && activeWindow() == window && element(at:nil) == field
        }
        return Editor(identity:EditorIdentity(field,window),original:original,expected:expected,replacesAll:plan.replacesAll,current:{
            guard focused(), contents() == original else { return false }
            if original.isEmpty { return true }
            guard let active = selection() else { return false }
            return active.location == range.location && active.length == range.length
        },inserted:{
            guard focused(), let value = contents() else { return false }
            return app.bundleIdentifier == "com.openai.codex" ? matchesAssistantText(value,expected) : value == expected
        })
    }
}
