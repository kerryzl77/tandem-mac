import AppKit

extension DesktopSafety {
    // Bind a "this window" instruction to an AX identity, never a reusable title.
    @MainActor static func applicationFocus(_ pid:pid_t) -> AXUIElement? {
        AXUIElementCreateApplication(pid).child("AXFocusedUIElement")
    }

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

    static func securityDialog(subrole: String) -> Bool {
        subrole == "AXSystemDialog" || subrole == "AXAlert"
    }

    // The macOS programs that ask for a password or a permission, by the name of their executable.
    // All of them live in /System, which nobody can write to. Found in macOS 27.2 in the programs' own
    // files. Some also show plain alerts. Nothing outside tells those apart, so they are the user's too.
    private static let authorityPrograms: Set<String> = [
        "SecurityAgent", "authorizationhost",                       // Administrator password, keychain access, authorization plug-ins
        "coreautha", "LocalAuthenticationRemoteService",            // Touch ID or password: a panel, or inside another app's window
        "AuthorizationPromptService", "UserNotificationCenter",     // Privacy permissions. tccd asks through both
        "universalAccessAuthWarn",                                  // Accessibility and input monitoring
        "CoreServicesUIAgent",                                      // Gatekeeper: opening software from the internet
        "NetAuthAgent",                                             // File server passwords
        "AuthKitUIMacService", "AKAuthorizationRemoteViewService",  // Apple Account, Sign in with Apple
        "AMSUIAuthenticationViewService_macOS", "PlatformSSOUIAgent",   // App Store and company sign-in
    ]
    static func asksForAuthority(_ program:String?) -> Bool {
        guard let program, program.hasPrefix("/System/") else { return false }
        return authorityPrograms.contains((program as NSString).lastPathComponent)
    }

    static func secureField(subrole:String, protected:Bool) -> Bool { protected || subrole == "AXSecureTextField" }

    // An app's own sheet or dialog counts only as a sign-in: a password field in it and a title that
    // says so. Neither is enough alone. The password field itself is the user's in every window.
    static func protectedSurface(role:String, subrole:String, protected:Bool, signsIn:()->Bool) -> Bool {
        if secureField(subrole:subrole,protected:protected) || securityDialog(subrole:subrole) { return true }
        guard role == "AXSheet" || role == "AXDialog" || subrole == "AXDialog" else { return false }
        return signsIn()
    }

    // How a surface is read. The desktop reads accessibility elements, tests a tree of their own.
    struct Surface<Node:Equatable> {
        var string: (Node,String) -> String
        var child: (Node,String) -> Node?
        var children: (Node) -> [Node]
        var hidden: (Node) -> Bool          // AXProtectedContent
        var program: (Node) -> String?      // The executable of the process that shows it.

        func protects(_ node:Node, signIns:Bool) -> Bool {
            protectedSurface(role:string(node,"AXRole"),subrole:string(node,"AXSubrole"),protected:hidden(node)) {
                signIns && controlRisk(string(node,"AXTitle") + " " + string(node,"AXDescription")) == .security && holdsPassword(node)
            }
        }
        // A space typed here is a character. Not so in a password field: that one is the user's.
        func takesText(_ node:Node) -> Bool {
            textRoles.contains(string(node,"AXRole")) && !secureField(subrole:string(node,"AXSubrole"),protected:hidden(node))
        }
        // The dialog itself names its Cancel button.
        func cancels(_ control:Node) -> Bool {
            var node = control
            for _ in 0..<8 {
                guard let up = child(node,"AXParent"), up != node else { return false }
                if child(up,"AXCancelButton") == control { return true }
                node = up
            }
            return false
        }
        // Files and rows are left out: an open panel can list thousands, and none is a field.
        private func holdsPassword(_ dialog:Node) -> Bool {
            var pending = children(dialog), next = 0
            while next < pending.count, next < 400 {
                let node = pending[next]
                next += 1
                if secureField(subrole:string(node,"AXSubrole"),protected:hidden(node)) { return true }
                if !["AXOutline","AXTable","AXBrowser","AXMenu"].contains(string(node,"AXRole")) { pending += children(node) }
            }
            return false
        }
    }

    // `front`: the program that gets the input when nothing under it can be read.
    static func receiver<Node:Equatable>(hit:Node?, window:Node?, defaultButton:Bool, front:()->String?,
                                         on surface:Surface<Node>) -> (control:Node?, secure:Bool) {
        func read(signIns:Bool) -> (control:Node?, secure:Bool) {
            receivingControl(hit:hit,window:window,defaultButton:defaultButton,
                role:{ surface.string($0,"AXRole") },parent:{ surface.child($0,"AXParent") },
                primary:{ surface.child($0,"AXDefaultButton") },protected:{ surface.protects($0,signIns:signIns) })
        }
        var found = read(signIns:true)
        // Cancel signs nobody in.
        if found.secure, !defaultButton, let control = found.control, surface.cancels(control) { found = read(signIns:false) }
        let programs = [hit,window].compactMap { $0 }.map(surface.program)
        return (found.control,found.secure || (programs.isEmpty ? [front()] : programs).contains(where:asksForAuthority))
    }

    // The selected node can be an image inside a button. Return can invoke
    // a window's default button even with no focused button. Pin both the
    // receiving control and the window to the review.
    struct Activation: Equatable {
        var window: AXUIElement?
        var control: AXUIElement?
        var label: String?
        var protected = false
    }

    static func receivingControl<Node:Equatable>(
        hit:Node?, window:Node?, defaultButton:Bool, role:(Node)->String,
        parent:(Node)->Node?, primary:(Node)->Node?, protected:(Node)->Bool
    ) -> (control:Node?, secure:Bool) {
        var node = hit
        var control: Node?
        var secure = window.map(protected) ?? false
        // Keep checking containing sheets after finding a button. A web
        // approval can use a plain button in a protected dialog.
        for _ in 0..<8 {
            guard let item = node, item != window else { break }
            if protected(item) { secure = true }
            let kind = role(item)
            if control == nil {
                if defaultButton { control = primary(item) }
                else if ["AXButton","AXMenuItem","AXLink"].contains(kind) { control = item }
                else if textRoles.contains(kind) { break }
            }
            if kind == "AXWebArea" { break }
            let next = parent(item)
            guard next != item else { break }
            node = next
        }
        if defaultButton && control == nil { control = window.flatMap(primary) }
        if defaultButton, let control, protected(control) { secure = true }
        return (control,secure)
    }

    private static var desktop: Surface<AXUIElement> {
        .init(string:{ $0.string($1) },child:{ $0.child($1) },children:{ $0.children },
              hidden:{ $0.attr("AXProtectedContent") as? Bool == true },program:program)
    }
    @MainActor static func takesText() -> Bool { element(at:nil).map(desktop.takesText) ?? false }

    // The button that a click at this point presses, by its own title, description or value. The point can lie on
    // an image or a text inside it. A menu item, a link or a field is no button.
    @MainActor public static func sendLike(_ point: CGPoint) -> Bool {
        guard let hit = element(at:point) else { return false }
        return sendButton(hit:hit,window:hit.child("AXWindow"),parent:{ $0.child("AXParent") },read:{ $0.string($1) })
    }
    static func sendButton<Node:Equatable>(hit: Node, window: Node?, parent: (Node) -> Node?,
                                           read: (Node,String) -> String) -> Bool {
        clickedControl(hit:hit,window:window,parent:parent,role:{ read($0,kAXRoleAttribute) }).map { found in
            read(found,kAXRoleAttribute) == "AXButton" && sendLikeControl { read(found,$0) }
        } ?? false
    }
    // The control that takes a click there: the first one from the point upwards. An image, a text or a group is none.
    static let pressedRoles = ["AXButton","AXLink","AXMenuItem","AXMenuBarItem","AXMenuButton","AXPopUpButton","AXCheckBox",
                               "AXRadioButton","AXDisclosureTriangle","AXSlider","AXIncrementor"]
    static func clickedControl<Node:Equatable>(hit: Node, window: Node?, parent: (Node) -> Node?, role: (Node) -> String) -> Node? {
        var node = Optional(hit)
        for _ in 0..<8 {
            guard let item = node, item != window, role(item) != "AXWebArea" else { return nil }
            if pressedRoles.contains(role(item)) || textRoles.contains(role(item)) { return item }
            let next = parent(item)
            guard next != item else { return nil }
            node = next
        }
        return nil
    }
    // Its role, or nil if this Mac cannot tell.
    @MainActor static func clickedRole(_ point: CGPoint) -> String? {
        element(at:point).flatMap { hit in
            clickedControl(hit:hit,window:hit.child("AXWindow"),parent:{ $0.child("AXParent") },role:{ $0.string("AXRole") })
        }?.string("AXRole")
    }

    @MainActor static func activation(at point:CGPoint?, defaultButton:Bool) -> Activation {
        let hit = element(at:point)
        let window = hit?.child("AXWindow") ?? (point == nil ? activeWindow() : nil)
        let receiver = receiver(hit:hit,window:window,defaultButton:defaultButton,front:{ program(at:point) },on:desktop)
        let control = receiver.control
        var label: String?
        if let control, !receiver.secure, control.attr("AXEnabled") as? Bool != false {
            label = controlLabel(role:control.string("AXRole"),read:control.string)
        }
        return Activation(window:window,control:control,label:label,protected:receiver.secure)
    }

    private static func program(_ pid:pid_t) -> String? {
        var path = [CChar](repeating:0,count:4096)
        return proc_pidpath(pid,&path,UInt32(path.count)) > 0 ? String(cString:path) : nil
    }
    private static func program(_ element:AXUIElement) -> String? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element,&pid) == .success ? program(pid) : nil
    }
    @MainActor private static func program(at point:CGPoint?) -> String? {
        let pid = point.map { clickTarget($0).ownerPID } ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
        return pid.flatMap(program)
    }

    // A plain push button shows nothing about what it does. One that keeps a state, opens
    // something, or steps, sorts or manages the window shows that in its accessibility data.
    static func plainButton(role:String, subrole:String, opens:Bool) -> Bool {
        guard role == "AXButton", !opens else { return false }
        switch subrole {
        case "AXToggle", "AXSwitch", "AXTabButton", "AXSortButton", "AXCloseButton", "AXMinimizeButton",
             "AXZoomButton", "AXFullScreenButton", "AXToolbarButton", "AXIncrementArrow", "AXDecrementArrow",
             "AXIncrementPage", "AXDecrementPage": return false
        default: return true
        }
    }

    // The sites a web page can act for: its own and those of every page embedded in it. Nil
    // when any of them is unknown. The last two parts of a host never tell one site's own
    // hosts apart, and only this process can compare the numbers. No address is kept.
    static func sites(page:String?, frames:[String?]) -> Set<Int>? {
        func site(_ address:String?) -> Int? {
            guard let address, let parts = URLComponents(string:address), ["http","https"].contains(parts.scheme?.lowercased() ?? ""),
                  let host = parts.host?.lowercased() else { return nil }
            // A number, this Mac's own name and a name without a dot can all be the same machine.
            let names = host.split(separator:".")
            guard names.count > 1, let last = names.last, last != "localhost", last.first?.isLetter == true,
                  !host.contains(":") else { return nil }
            return names.suffix(2).joined(separator:".").hashValue
        }
        guard let own = site(page) else { return nil }
        var found: Set<Int> = [own]
        // A blank frame has no site of its own. The page that made it is in this list.
        for frame in frames where frame?.lowercased().hasPrefix("about:") != true {
            guard let other = site(frame) else { return nil }
            found.insert(other)
        }
        return found
    }
    static func writesMessages(role:String, composer:@autoclosure () -> Bool) -> Bool { role == "AXTextArea" || composer() }

    // Describe the destination without reading text field contents.
    @MainActor static func focusedControl() -> (role: String, label: String, window: String) {
        guard let field = element(at:nil) else { return ("", "", "") }
        let role = field.string("AXRole")
        var attributes = ["AXTitle","AXDescription","AXPlaceholderValue","AXHelp"]
        if role == "AXButton" { attributes.append("AXValue") }
        let labels = attributes.map(field.string).filter { !$0.isEmpty }
        let label = strongestLabel(labels) ?? ""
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
    struct Attachment {
        let label: String
        let fileName: String?
    }

    static func attachment(read:(String)->String?) -> Attachment? {
        let label: String
        switch read("AXRole") {
        case "AXStaticText":
            guard let value = read("AXValue")?.trimmingCharacters(in:.whitespacesAndNewlines),
                  value.lowercased().hasPrefix("attached ") else { return nil }
            label = value
        case "AXButton", "AXImage", "AXGroup":
            guard let description = read("AXDescription") else { return nil }
            label = description
            guard label.range(of:#"(?i)^(?:remove attachment|remove file|attached file)\b"#,
                                  options:.regularExpression) != nil else { return nil }
        default: return nil
        }
        // Descriptions can include sizes, tooltips or translations. Compare
        // only independently exposed filenames. Keep paths out of the card.
        var name: String?
        if let path = read("AXFilename"), !path.isEmpty {
            name = (path as NSString).lastPathComponent
        } else if let raw = read("AXURL"), let url = URL(string:raw), url.isFileURL, !url.hasDirectoryPath {
            name = url.lastPathComponent
        }
        return Attachment(label:label,fileName:name)
    }

    @MainActor static func attachments() -> [Attachment] {
        guard let parent = element(at:nil)?.child("AXParent") else { return [] }
        let peers = parent.children + (parent.child("AXParent")?.children ?? [])
        return peers.compactMap { item in
            attachment { key in
                let raw = item.attr(key)
                return raw as? String ?? (raw as? URL)?.absoluteString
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
        guard let field = element(at:nil), isComposer(at:nil) else { return nil }
        return reviewText(field)
    }

    @MainActor static func reviewText(_ field: AXUIElement) -> String? {
        guard ["AXTextArea","AXTextField"].contains(field.string("AXRole")),
              field.string("AXSubrole") != "AXSecureTextField",
              field.attr("AXProtectedContent") as? Bool != true else { return nil }
        return editorText(field)
    }

    static func composer(role: String, metadata: String, sendNearby: Bool) -> Bool {
        guard ["AXTextField","AXTextArea","AXComboBox"].contains(role) else { return false }
        return sendNearby || metadata.range(of: #"(?i)\b(message|chat|reply|compose|recipient)\b|消息|回复|聊天"#,
                                             options:.regularExpression) != nil
    }

    @MainActor package static func isComposer(at point: CGPoint?) -> Bool { element(at:point).map(isComposer) ?? false }
    @MainActor private static func isComposer(_ field:AXUIElement) -> Bool {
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

    // A rich editor’s accessibility value can add LF between a separating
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

    // The control may be disabled until the first edit. Resolve it separately
    // from activation so blank editors and unreadable drafts keep an identity.
    @MainActor private static func pairedControl(_ field:AXUIElement, window:AXUIElement) -> Submission? {
        guard field.string("AXRole") == "AXTextArea",
              let (button,action) = submissionControl(field:field,
                parent:{ $0.child("AXParent") }, children:{ $0.children }, role:{ $0.string("AXRole") },
                action:{ child in
                    guard let label = controlLabel(role:"AXButton",read:child.string),
                          submissionLabel(actionName(label),includingPublic:true) else { return nil }
                    return label
                }), button.child("AXWindow") == window else { return nil }
        return Submission(field:field,button:button,window:window,action:action)
    }

    @MainActor static func submission(at point: CGPoint?) -> Submission? {
        guard let window = activeWindow(), let field = element(at:nil), field.child("AXWindow") == window,
              field.string("AXSubrole") != "AXSecureTextField", field.attr("AXProtectedContent") as? Bool != true,
              let pair = pairedControl(field,window:window),
              pair.button.attr("AXEnabled") as? Bool == true else { return nil }
        let button = pair.button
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
        return pair
    }
}

extension DesktopSafety {
    // The separate recipient field of a compose form. The field itself is the
    // form's identity: another window or a reopened form has another one.
    package struct Addressee: Equatable {
        let field: AXUIElement
        package let shown: String
        // True only for another person or address. Two names, or two full addresses,
        // can be compared. A name against an address, a list, a shared or shortened
        // name and an empty field cannot, because apps rewrite those themselves.
        package func changed(from old: Self) -> Bool {
            guard field == old.field, let a = Self.mailbox(shown), let b = Self.mailbox(old.shown) else { return false }
            if a.address != nil || b.address != nil { return a.address != nil && b.address != nil && a.address != b.address }
            return !a.names.isEmpty && !b.names.isEmpty
                && !a.names.contains { x in b.names.contains { x.hasPrefix($0) || $0.hasPrefix(x) } }
        }
        private static func mailbox(_ shown: String) -> (names:[String], address:String?)? {
            let whole = shown.folding(options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],locale:nil)
                .trimmingCharacters(in:.whitespacesAndNewlines)
            guard !whole.contains(where:{ ",;、".contains($0) }) else { return nil }
            var address = whole
            if let open = whole.firstIndex(of:"<") {
                guard whole.last == ">" else { return nil }
                address = String(whole[whole.index(after:open)...].dropLast())
            }
            guard address.contains("@") else {
                // Letters only. Digits can be one phone number written in two ways.
                return (whole.split { !$0.isLetter }.map(String.init),nil)
            }
            let parts = address.split(separator:"@",omittingEmptySubsequences:false)
            guard parts.count == 2, !parts.contains(""), !address.contains(where:\.isWhitespace) else { return nil }
            return ([],address)
        }
    }

    static func addressesForm(_ label: String) -> Bool { fieldName(label) == "to" }
    private static func fieldName(_ label: String) -> String {
        label.trimmingCharacters(in:.whitespacesAndNewlines.union([":"])).lowercased()
    }

    // One window with one recipient field and one message area, and focus in either.
    // Any other filled field except the subject may add a recipient, so then nothing is known.
    static func composeForm<Element:Equatable>(
        window:Element, focus:Element, children:(Element)->[Element], role:(Element)->String,
        label:(Element)->String, editable:(Element)->Bool, value:(Element)->String?
    ) -> (field:Element, shown:String, body:String)? {
        var pending = [window], visited = 0, fields = [Element](), bodies = [Element]()
        while let item = pending.popLast() {
            visited += 1
            guard visited <= 256 else { return nil }
            switch role(item) {
            case "AXTextField", "AXComboBox", "AXSearchField":
                let name = fieldName(label(item))
                if addressesForm(name) { fields.append(item) }
                else if name != "subject", value(item) != "" { return nil }
            case "AXTextArea": if item == focus || editable(item) { bodies.append(item) }
            default: pending += children(item)
            }
        }
        guard fields.count == 1, bodies.count == 1, focus == fields[0] || focus == bodies[0],
              let shown = value(fields[0]), let body = value(bodies[0]), shown.count <= 200,
              !shown.unicodeScalars.contains(where:{ $0.properties.isBidiControl || $0.properties.generalCategory == .control || $0.value == 0xFFFC })
        else { return nil }
        return (fields[0],shown,body)
    }

    @MainActor static func composeForm() -> (to:Addressee, body:String)? {
        guard let focus = element(at:nil), let window = focus.child("AXWindow") else { return nil }
        return composeForm(window:window,focus:focus,children:{ $0.children },role:{ $0.string("AXRole") },
            label:{ controlLabel(role:$0.string("AXRole"),read:$0.string) ?? "" },
            editable:{
                var settable = DarwinBoolean(false)
                return AXUIElementIsAttributeSettable($0,"AXValue" as CFString,&settable) != .success || settable.boolValue
            },value:{ reviewText($0) }).map { (Addressee(field:$0.field,shown:$0.shown),$0.body) }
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
        init?(_ field:AXUIElement) {
            guard let window = field.child("AXWindow") else { return nil }
            self.init(field,window)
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
        let paired: Bool
        let current: @MainActor () -> Bool
        let inserted: @MainActor () -> Bool
    }

    static func plannedEdit(_ original: String, selection: NSRange, text: String, paired: Bool)
        -> (expected: String, replacesAll: Bool)? {
        guard let indices = Range(selection,in:original) else { return nil }
        // An empty Electron paragraph exposes one whitespace character before
        // the first keystroke. Insertion replaces that placeholder. Keep the
        // original for the preflight and compare the result without trimming.
        if paired, selection == NSRange(location:0,length:0), original == "\n" || original == "\u{a0}" {
            return (text,true)
        }
        return (original.replacingCharacters(in:indices,with:text), selection.length == original.utf16.count)
    }

    // Local to one edit. A later AX read may supply missing data, but cannot
    // substitute a different target or replace a value we already observed.
    final class EditorRead {
        enum Failure: String {
            case app, window, focus, owner, mismatch, role, protected, value, selection, range, changed
            var maySettle: Bool {
                switch self {
                case .value, .selection: true
                default: false
                }
            }
        }
        var failure = Failure.value
        private var window: AXUIElement?
        private var field: AXUIElement?
        private var original: String?
        func observe(window: AXUIElement, field: AXUIElement?) -> Bool {
            if let prior = self.window, prior != window { return false }
            if let prior = self.field, prior != field { return false }
            self.window = window
            self.field = field
            return true
        }
        func observe(value: String) -> Bool {
            if let original, original != value { return false }
            original = value
            return true
        }
        func refuse(_ cause: Failure) -> Editor? { failure = cause; return nil }
    }

    static func supportsEdit(role:String,allowSingleLine:Bool) -> Bool {
        role == "AXTextArea" || (allowSingleLine && textRoles.contains(role))
    }

    @MainActor static func editor(for text: String, allowSingleLine: Bool = false,
                                  read: EditorRead = EditorRead()) -> Editor? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return read.refuse(.app) }
        guard let window = activeWindow() else { return read.refuse(.window) }
        let focus = element(at:nil)
        guard read.observe(window:window,field:focus) else { return read.refuse(.changed) }
        guard let field = focus else { return read.refuse(.focus) }
        guard let owner = field.child("AXWindow") else { return read.refuse(.owner) }
        guard owner == window else { return read.refuse(.mismatch) }
        guard supportsEdit(role:field.string("AXRole"),allowSingleLine:allowSingleLine)
            else { return read.refuse(.role) }
        guard field.string("AXSubrole") != "AXSecureTextField",
              field.attr("AXProtectedContent") as? Bool != true else { return read.refuse(.protected) }
        func contents() -> String? { editorText(field) }
        guard let original = contents() else { return read.refuse(.value) }
        guard read.observe(value:original) else { return read.refuse(.changed) }
        func selection() -> CFRange? {
            guard let raw = field.attr("AXSelectedTextRange"), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            var range = CFRange()
            return AXValueGetValue(raw as! AXValue,.cfRange,&range) ? range : nil
        }
        // Never infer a caret at zero from a missing first selection read.
        guard let range = selection() ?? (original.isEmpty ? CFRange(location:0,length:0) : nil)
            else { return read.refuse(.selection) }
        // Record the remaining failure cause before planning. The caller
        // consults it only if this read returns nil.
        read.failure = .range
        let paired = pairedControl(field,window:window) != nil
        guard let plan = plannedEdit(original, selection:NSRange(location:range.location,length:range.length),
                                     text:text, paired:paired) else { return nil }
        let expected = plan.expected
        let identity = EditorIdentity(field,window)
        func focused() -> Bool {
            app.isActive && activeWindow() == window && element(at:nil) == field
                && field.child("AXWindow") == window && EditorIdentity(field,window) == identity
                && field.string("AXSubrole") != "AXSecureTextField" && field.attr("AXProtectedContent") as? Bool != true
        }
        return Editor(identity:identity,original:original,expected:expected,replacesAll:plan.replacesAll,paired:paired,current:{
            guard focused(), contents() == original else { return false }
            if original.isEmpty { return true }
            guard let active = selection() else { return false }
            return active.location == range.location && active.length == range.length
        },inserted:{
            guard focused(), let value = contents() else { return false }
            return paired ? matchesAssistantText(value,expected) : value == expected
        })
    }
}
