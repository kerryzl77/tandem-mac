import AppKit

extension DesktopSafety {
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

    static func composer(role: String, metadata: String, sendNearby: Bool) -> Bool {
        guard ["AXTextField","AXTextArea","AXComboBox"].contains(role) else { return false }
        return sendNearby || metadata.range(of: #"(?i)\b(message|chat|reply|compose|recipient)\b|消息|回复|聊天"#,
                                             options:.regularExpression) != nil
    }

    @MainActor static func isComposer(at point: CGPoint?) -> Bool {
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
