import AppKit

// Read only role, geometry and ownership until a trial has a new editor.
extension AXUIElement {
    func attribute(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, name as CFString, &value) == .success else { return nil }
        return value
    }
    func element(_ name: String) -> AXUIElement? {
        guard let value = attribute(name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    var role: String { attribute("AXRole") as? String ?? "" }
    var text: String? { attribute("AXValue") as? String }
    var focus: AXUIElement? { element("AXFocusedUIElement") }
    var window: AXUIElement? { element("AXFocusedWindow") }
    var windows: [AXUIElement] { attribute("AXWindows") as? [AXUIElement] ?? [] }
    var frame: CGRect? {
        var point = CGPoint.zero, size = CGSize.zero
        guard let p = attribute("AXPosition"), let s = attribute("AXSize"),
              AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    func press(_ titles: [String], depth: Int = 5) -> Bool {
        if role == "AXButton", let title = attribute("AXTitle") as? String, titles.contains(title) {
            return AXUIElementPerformAction(self, kAXPressAction as CFString) == .success
        }
        guard depth > 0, !["AXTable", "AXOutline", "AXWebArea", "AXTextArea"].contains(role),
              let children = attribute("AXChildren") as? [AXUIElement] else { return false }
        return children.contains { $0.press(titles, depth: depth - 1) }
    }
}

extension AXUIElement {
    func find(_ kind: String, title: String? = nil, depth: Int = 4) -> AXUIElement? {
        if role == kind, title == nil || attribute("AXTitle") as? String == title { return self }
        guard depth > 0, !["AXTextArea", "AXTable", "AXOutline", "AXToolbar"].contains(role) else { return nil }
        for child in attribute("AXChildren") as? [AXUIElement] ?? [] {
            if let match = child.find(kind, title: title, depth: depth - 1) { return match }
        }
        return nil
    }

    var rowCount: Int? { (attribute("AXRows") as? [AXUIElement])?.count }
    var selected: AXUIElement? {
        guard let rows = attribute("AXSelectedRows") as? [AXUIElement], rows.count == 1 else { return nil }
        return rows[0]
    }
}

extension AXUIElement {
    // Notes exposes a range instead of AXValue on its editor. Read only
    // the trial's five characters, and only after verifying the new row.
    var trialText: String? {
        if let text { return text }
        guard let count = attribute("AXNumberOfCharacters") as? Int else { return nil }
        if count == 0 { return "" }
        guard count == 5 else { return nil }
        var range = CFRange(location: 0, length: count)
        var result: CFTypeRef?
        guard let val = AXValueCreate(.cfRange, &range),
              AXUIElementCopyParameterizedAttributeValue(self, "AXStringForRange" as CFString,
                                                          val, &result) == .success else { return nil }
        return result as? String
    }
}
